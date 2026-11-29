"""Doctor <-> patient messages on a patient's thread. Text, plus one optional attachment per message (voice note, video note, file).
Live: every new message, read receipt and typing hint is pushed to pages watching the patient (WS /ws/watch/{patient_id}, see ingest.py).
Attachment bytes go to UPLOAD_DIR/<random key> (the same /data volume as raw sensor logs); the DB keeps only name/type/size/key.
ponytail: local disk, one server. Swap _save/_path for an S3/MinIO client if the API ever runs on more than one host."""
import os
import secrets
from datetime import datetime, timezone
from pathlib import Path

import anyio
from fastapi import APIRouter, Depends, HTTPException, Query, Request
from fastapi.responses import FileResponse
from sqlalchemy import select, update
from sqlalchemy.orm import Session as Db

import ingest
from db import get_db
from models import Message, User
from schemas import MessageIn, MessageOut, UserOut
from security import patient_access
from settings import get_settings

router = APIRouter(prefix="/api/patients/{patient_id}/messages", tags=["messages"])
UPLOAD_DIR = Path(os.environ.get("IMU_UPLOAD_DIR", ingest.RAW_DIR.parent / "uploads"))
# Served inline (played/shown in the page). Anything else downloads as an opaque file, so an uploaded .html/.svg can never run on our origin.
INLINE = ("audio/", "video/", "image/png", "image/jpeg", "image/gif", "image/webp")


def _out(m: Message, name: str) -> MessageOut:
    return MessageOut(id=m.id, patient_id=m.patient_id, from_user=m.from_user, from_name=name, body=m.body, created_at=m.created_at,
                      read_at=m.read_at, file_name=m.file_name, file_type=m.file_type, file_size=m.file_size)


def _mark_read(s: Db, patient_id: int, user: UserOut) -> datetime | None:
    """The other side's unread messages become read. Admin looking in is not a recipient. Returns the time if anything changed."""
    if user.role == "admin":
        return None
    now = datetime.now(timezone.utc)
    n = s.execute(update(Message).where(Message.patient_id == patient_id, Message.from_user != user.id, Message.read_at.is_(None))
                  .values(read_at=now)).rowcount
    s.commit()
    return now if n else None


@router.get("", response_model=list[MessageOut])
def list_messages(patient_id: int, user: UserOut = Depends(patient_access), s: Db = Depends(get_db)):
    rows = s.execute(select(Message, User.name).join(User, User.id == Message.from_user).where(Message.patient_id == patient_id)
                     .order_by(Message.created_at, Message.id)).all()
    out = [_out(m, n) for m, n in rows]  # before marking: the reader's page uses read_at=None to place its "New messages" line
    if at := _mark_read(s, patient_id, user):
        anyio.from_thread.run(ingest.notify_patient, patient_id, {"type": "read", "by": user.id, "at": at.isoformat()})
    return out


@router.post("/read", status_code=204)
def mark_read(patient_id: int, user: UserOut = Depends(patient_access), s: Db = Depends(get_db)):
    """Called by an open thread when a message arrives live, so the sender sees 'Seen' without a reload."""
    if at := _mark_read(s, patient_id, user):
        anyio.from_thread.run(ingest.notify_patient, patient_id, {"type": "read", "by": user.id, "at": at.isoformat()})


@router.post("", response_model=MessageOut, status_code=201)
def send(patient_id: int, body: MessageIn, user: UserOut = Depends(patient_access), s: Db = Depends(get_db)):
    m = Message(patient_id=patient_id, from_user=user.id, body=body.body)
    s.add(m)
    s.commit()
    s.refresh(m)
    out = _out(m, user.name)
    anyio.from_thread.run(ingest.notify_patient, patient_id, {"type": "message", "message": out.model_dump(mode="json")})
    return out


@router.post("/file", response_model=MessageOut, status_code=201, openapi_extra={
    "requestBody": {"required": True, "content": {"application/octet-stream": {"schema": {"type": "string", "format": "binary"}}}}})
async def send_file(request: Request, patient_id: int, name: str = Query(min_length=1, max_length=200),
                    body: str = Query(default="", max_length=2000), user: UserOut = Depends(patient_access), s: Db = Depends(get_db)):
    """Raw request body = the file; its Content-Type header = the file's type. Raw (not multipart) so no extra dependency and no buffering."""
    cap = get_settings().upload_max_mb * 1024 * 1024
    if int(request.headers.get("content-length") or 0) > cap:
        raise HTTPException(413, f"file too large (max {get_settings().upload_max_mb} MB)")
    ctype = (request.headers.get("content-type") or "application/octet-stream").split(";")[0].strip().lower()[:100]
    key = secrets.token_hex(16)
    UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
    path, size = UPLOAD_DIR / key, 0
    try:
        with path.open("wb") as f:
            async for chunk in request.stream():
                size += len(chunk)
                if size > cap:
                    raise HTTPException(413, f"file too large (max {get_settings().upload_max_mb} MB)")
                f.write(chunk)
        if size == 0:
            raise HTTPException(422, "empty file")
    except BaseException:
        path.unlink(missing_ok=True)
        raise
    m = Message(patient_id=patient_id, from_user=user.id, body=body.strip(), file_key=key, file_name=Path(name).name[:200] or "file",
                file_type=ctype, file_size=size)
    s.add(m)
    s.commit()
    s.refresh(m)
    out = _out(m, user.name)
    await ingest.notify_patient(patient_id, {"type": "message", "message": out.model_dump(mode="json")})
    return out


@router.get("/{message_id}/file", response_class=FileResponse)
def get_file(patient_id: int, message_id: int, download: bool = False, _: UserOut = Depends(patient_access), s: Db = Depends(get_db)):
    m = s.get(Message, message_id)
    if m is None or m.patient_id != patient_id or not m.file_key or not (UPLOAD_DIR / m.file_key).is_file():
        raise HTTPException(404, "not found")
    inline = not download and m.file_type.startswith(INLINE)
    # FileResponse answers Range requests, so video/audio can seek. sandbox CSP: even an inline PDF cannot script our origin.
    return FileResponse(UPLOAD_DIR / m.file_key, media_type=m.file_type if inline else "application/octet-stream", filename=m.file_name,
                        content_disposition_type="inline" if inline else "attachment",
                        headers={"X-Content-Type-Options": "nosniff", "Content-Security-Policy": "sandbox", "Cache-Control": "private, max-age=86400"})
