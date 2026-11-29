"""Raw-signal replay trace for one session, and CSV export of a patient's reps."""
import csv
import io
import json
from datetime import datetime, timezone
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import Response
from sqlalchemy import select
from sqlalchemy.orm import Session as Db

import ingest
import report
from db import get_db
from models import Patient, Rep, Session
from orientation import Tilt
from schemas import MethodItem, Trace, TracePoint, UserOut
from security import patient_access, require_role

router = APIRouter(prefix="/api", tags=["reports"])

RATE_HZ = 20.0
WARMUP_MS = 2000


def _raw_path(raw_file: str | None) -> Path:
    """Resolve a session's raw_file to a real file inside RAW_DIR, else 404 (no path traversal)."""
    if not raw_file:
        raise HTTPException(404, "this session has no raw sensor file")
    root = ingest.RAW_DIR.resolve()
    p = Path(raw_file)
    for cand in ([p] if p.is_absolute() else [root / p, root / p.name]):
        try:
            r = cand.resolve()
        except OSError:
            continue
        if r.is_relative_to(root) and r.is_file():
            return r
    raise HTTPException(404, "raw sensor file not found (missing, moved, or outside the raw data directory)")


def _raw_paths(ses: Session, start: float, end: float) -> list[Path]:
    """Every raw log of the session's device that overlaps it. A new log starts on each server run, so a session can span
    several (API restarted mid-session) or have raw_file unset (started before the wristband connected)."""
    found = []
    if ses.raw_file:
        try:
            found.append(_raw_path(ses.raw_file))
        except HTTPException:
            pass
    for p in ingest.RAW_DIR.resolve().glob(f"{ses.device_id}_*.jsonl"):
        try:
            opened = datetime.strptime(p.stem.rsplit("_", 1)[1], "%Y%m%d-%H%M%S").timestamp() * 1000  # local time, as ingest names it
        except (IndexError, ValueError):
            continue
        if opened <= end and p.stat().st_mtime * 1000 >= start - WARMUP_MS and p not in found:
            found.append(p)
    if not found:
        raise HTTPException(404, "no raw sensor file for this session")
    return sorted(found, key=lambda p: p.stem.rsplit("_", 1)[-1])


def _tares(raw: Path) -> list[tuple[float, float]]:
    """Load cell zero points (POST /api/tare_load) logged next to the session's game reps; none = firmware boot tare only."""
    p = ingest.PROCESSED_DIR / (raw.stem + ".gamereps.jsonl")
    out = []
    if p.is_file():
        for line in p.open(encoding="utf-8"):
            try:
                e = json.loads(line)
                if e.get("event") == "tare_load":
                    out.append((e["server_time_ms"], e["offset_counts"]))
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
    return out


def _ms(dt: datetime) -> float:
    return (dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)).timestamp() * 1000


@router.get("/sessions/{session_id}/trace", response_model=Trace)
def trace(session_id: int, user: UserOut = Depends(require_role("doctor", "admin")), s: Db = Depends(get_db)):
    ses = s.get(Session, session_id)
    if ses is None:
        raise HTTPException(404, "no such session")
    if user.role == "doctor" and s.scalar(select(Patient.doctor_id).where(Patient.user_id == ses.patient_id)) != user.id:
        raise HTTPException(403, "forbidden")
    start = _ms(ses.started_at)
    end = _ms(ses.ended_at) if ses.ended_at else datetime.now(timezone.utc).timestamp() * 1000
    tilt, pts, t0, next_t, load, last = Tilt(), [], None, None, None, None
    step_us = 1e6 / RATE_HZ
    for path in _raw_paths(ses, start, end):
        tares = _tares(path)  # [(server_time_ms, offset_counts)], ascending
        with path.open(encoding="utf-8") as f:  # streamed line by line
            for line in f:
                try:
                    b = json.loads(line)
                    t = b["server_time_ms"]
                    if b.get("device_id", ses.device_id) != ses.device_id or not start - WARMUP_MS <= t <= end:
                        continue
                    samples = b["samples"]
                except (ValueError, KeyError, TypeError):
                    continue
                live = t >= start
                if b.get("load") is not None:
                    off = next((o for tt, o in reversed(tares) if tt <= t), 0.0)
                    load = round((b["load"] - off) / ingest.LOAD_SCALE, 3)
                for x in samples:
                    ts = x["timestamp"]
                    if last is not None and ts <= last[0] and t0 is not None:
                        # device clock restarted (wristband reboot / new log): keep the time axis going by server time
                        t0 = ts - (last[0] - t0) - (t - last[1]) * 1000
                        next_t = ts
                    last = (ts, t)
                    a, g = x["accel"], x["gyro"]
                    pitch, roll = tilt.update(ts, a["x"], a["y"], a["z"], g["x"], g["y"])
                    if not live:
                        continue
                    if t0 is None:
                        t0 = next_t = ts
                    if ts >= next_t:
                        pts.append(TracePoint(t_s=round((ts - t0) / 1e6, 3), pitch=round(pitch, 2), roll=round(roll, 2), load=load))
                        next_t = ts + step_us
    return Trace(session_id=session_id, rate_hz=RATE_HZ, points=pts)


def _safe(v):
    """Neutralize spreadsheet formula injection in text cells."""
    return "'" + v if isinstance(v, str) and v[:1] in ("=", "+", "-", "@", "\t", "\r") else v


@router.get("/methods", response_model=list[MethodItem])
def methods(_: UserOut = Depends(require_role("doctor", "admin"))):
    """How each measure is produced, in plain words (doctor reference page and the Word report appendix)."""
    return report.methods()


@router.get("/patients/{patient_id}/reps.csv")
def reps_csv(patient_id: int, _: UserOut = Depends(patient_access), s: Db = Depends(get_db)):
    out = io.StringIO()
    w = csv.writer(out)
    w.writerow(["session_id", "ts", "level", "task", "rep", "duration_s", "pitch_range_deg", "roll_range_deg", "peak_speed_dps", "speed_peaks", "quality", "peak_load_kg"])
    q = select(Rep).join(Session, Session.id == Rep.session_id).where(Session.patient_id == patient_id).order_by(Session.started_at, Session.id, Rep.id)
    for r in s.scalars(q):
        w.writerow([_safe(v) for v in (r.session_id, r.ts.isoformat(), r.level, r.task, r.rep, r.duration_s, r.pitch_range_deg, r.roll_range_deg,
                                       r.peak_speed_dps, r.speed_peaks, r.quality, r.peak_load_kg)])
    return Response(out.getvalue(), media_type="text/csv", headers={"Content-Disposition": f'attachment; filename="patient_{patient_id}_reps.csv"'})
