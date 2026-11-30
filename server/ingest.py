"""IMU ingestion: device stream, live views, game events (routes on `router`, mounted by main.py).

ESP32 --(WS /ws/imu or POST /api/imu)--> validate --> raw JSONL log + live broadcast (/ws/live)
                                                  --> tilt (orientation.py) --> UDP to Godot game
Raw data is never modified.
"""
import asyncio
import hashlib
import json
import math
import os
import socket
import time
from collections import deque
from pathlib import Path
from typing import Literal

import anyio

from fastapi import APIRouter, Depends, HTTPException, Request, WebSocket, WebSocketDisconnect
from starlette.requests import HTTPConnection
from sqlalchemy import select
from pydantic import BaseModel, ConfigDict, Field, ValidationError, field_validator, model_validator

import bindings
import db
import models as m
from features import ENTER_DEG, EXIT_DEG, WristReps, diff, pick, window_features
from orientation import Tilt
from schemas import RepOut
from quality import N_LEVELS, Q_DOWN, Q_UP, level_quality, next_level, score
from security import user_from_token, verify_secret
from settings import get_settings

# Sensor full-scale from firmware config (ESP_32/IMU_test: ACCEL_CONFIG0=0x08, GYRO_CONFIG0=0x08).
# Change these if firmware FS changes. These are sensor limits, not clinical thresholds.
ACCEL_LIMIT_G = 16.0
GYRO_LIMIT_DPS = 2000.0
RAW_DIR = Path(os.environ.get("IMU_RAW_DIR", Path(__file__).resolve().parent.parent / "data" / "raw"))
PROCESSED_DIR = Path(os.environ.get("IMU_PROCESSED_DIR", RAW_DIR.parent / "processed"))  # derived reps, never mixed with raw
ADAPT = os.environ.get("IMU_ADAPT", "1") == "1"  # choose the next level from quality (else fixed progression); dashboard toggle
REP_AXIS = os.environ.get("IMU_REP_AXIS", "roll")  # roll = pronation/supination, pitch = forearm raise/lower (features.py)
# Load cell (HX711 on the same ESP32): firmware sends tared raw counts as "load"; the game gets counts / LOAD_SCALE.
# PLACEHOLDER 80000 counts per kg (typical 5 kg bar cell, NOT measured): replace with the CAL_FACTOR from a known weight (README).
# Negative flips the sign.
LOAD_SCALE = get_settings().load_scale  # env var or server/.env
RATE_WINDOW = 200  # samples used to estimate sample rate

# Godot game (imu-rehab-game/main.gd) listens on UDP 4242 for {"pitch", "roll", "trunk_lean"} in degrees.
GAME_ADDR = (os.environ.get("GAME_HOST", "127.0.0.1"), int(os.environ.get("GAME_PORT", "4242")))
# Mounting knobs: set to 1 if reaching forward/right moves the cursor the wrong way.
FLIP_PITCH = os.environ.get("GAME_FLIP_PITCH") == "1"
FLIP_ROLL = os.environ.get("GAME_FLIP_ROLL") == "1"
game_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)


class Vec3(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)
    x: float
    y: float
    z: float


class Sample(BaseModel):
    timestamp: int = Field(ge=0)  # device clock, microseconds (esp_timer_get_time)
    accel: Vec3  # g
    gyro: Vec3  # deg/s

    @field_validator("accel")
    @classmethod
    def accel_in_range(cls, v):
        if max(abs(v.x), abs(v.y), abs(v.z)) > ACCEL_LIMIT_G:
            raise ValueError(f"accel exceeds ±{ACCEL_LIMIT_G} g")
        return v

    @field_validator("gyro")
    @classmethod
    def gyro_in_range(cls, v):
        if max(abs(v.x), abs(v.y), abs(v.z)) > GYRO_LIMIT_DPS:
            raise ValueError(f"gyro exceeds ±{GYRO_LIMIT_DPS} dps")
        return v


class Batch(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)
    device_id: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_-]+$")
    seq: int = Field(ge=0)  # increments by 1 per batch; gaps = lost packets
    samples: list[Sample] = Field(min_length=1, max_length=500)
    load: float | None = None  # tared HX711 counts, latest reading; absent when no load cell is fitted

    @model_validator(mode="after")
    def timestamps_increase(self):
        ts = [s.timestamp for s in self.samples]
        if any(b <= a for a, b in zip(ts, ts[1:])):
            raise ValueError("sample timestamps must strictly increase")
        return self


class ClockMap:
    """Device clock (us) -> server wall clock (ms). The ESP32 queues batches during Wi-Fi stalls and sends them in a
    burst, so arrival time is not capture time. offset = min over recent batches of (arrival - device time): the
    least-delayed batch shows the true offset, later ones are just late. Reset when the device reboots."""

    def __init__(self):
        self.offsets = deque(maxlen=3000)  # ~5 min of batches

    def add(self, received_ms, device_us):
        self.offsets.append(received_ms - device_us / 1000)

    def wall(self, device_us):
        return device_us / 1000 + min(self.offsets)


class Device:
    def __init__(self, device_id: str):
        self.packets = self.samples = self.dropped = self.resets = 0
        self.last_seq = None
        self.last_seen = None
        self.connected = False
        self.ws = None  # the device's /ws/imu socket, used to send haptic cues back
        self.times = deque(maxlen=RATE_WINDOW)
        self.tilt = Tilt()
        self.reps = WristReps()
        self.load = None  # latest load cell value in game units
        self.load_raw = None  # latest raw counts from the firmware
        self.load_offset = 0.0  # counts treated as zero force, set by POST /api/tare_load (the game's Start level / Z)
        self.last_rep = None
        self.clock = ClockMap()
        self.buf = deque(maxlen=6000)  # (wall_ms, pitch, roll, |gyro|) ~60 s at 100 Hz, to pair sensor data with game events
        self.load_buf = deque(maxlen=1000)  # (wall_ms, load) one per batch (~10/s), ~100 s, for the peak load of a rep
        self.game_reps = []
        self.run = []  # reps of the level being played now
        self.level = 1  # game level (1-9) of the last reported rep
        RAW_DIR.mkdir(parents=True, exist_ok=True)
        self.path = RAW_DIR / f"{device_id}_{time.strftime('%Y%m%d-%H%M%S')}.jsonl"
        self.log = self.path.open("a", buffering=1)  # line-buffered: a crash loses at most one line
        PROCESSED_DIR.mkdir(parents=True, exist_ok=True)
        self.reps_log = (PROCESSED_DIR / (self.path.stem + ".reps.jsonl")).open("a", buffering=1)
        self.game_log = (PROCESSED_DIR / (self.path.stem + ".gamereps.jsonl")).open("a", buffering=1)

    def update(self, batch: Batch, received_ms: int):
        first_t = batch.samples[0].timestamp
        if self.last_seq is not None and (batch.seq <= self.last_seq or (self.times and first_t <= self.times[-1])):
            # seq/clock went backwards: device rebooted (or reordered packet). Restart rate estimate.
            self.resets += 1
            self.times.clear()
            self.tilt = Tilt()
            self.reps = WristReps()
            self.clock = ClockMap()
            self.load_buf.clear()  # wall times came from the old clock mapping
        elif self.last_seq is not None:
            self.dropped += batch.seq - self.last_seq - 1
        self.last_seq = batch.seq
        self.clock.add(received_ms, batch.samples[-1].timestamp)
        self.last_seen = received_ms
        self.packets += 1
        self.samples += len(batch.samples)
        self.times.extend(s.timestamp for s in batch.samples)
        if batch.load is not None:
            self.load_raw = batch.load
            self.load = (batch.load - self.load_offset) / LOAD_SCALE
            self.load_buf.append((self.clock.wall(batch.samples[-1].timestamp), self.load))
        for s in batch.samples:
            pitch, roll = self.tilt.update(s.timestamp, s.accel.x, s.accel.y, s.accel.z, s.gyro.x, s.gyro.y)
            wall_ms = self.clock.wall(s.timestamp)
            self.buf.append((wall_ms, pitch, roll, math.sqrt(s.gyro.x**2 + s.gyro.y**2 + s.gyro.z**2)))
            rep = self.reps.update(s.timestamp, *pick(REP_AXIS, pitch, roll, s.gyro.x, s.gyro.y))
            if rep:
                self.last_rep = rep
                self.reps_log.write(json.dumps(rep) + "\n")

    def angle(self):
        """Current angle on the rep axis (deg), or None before data."""
        return self.tilt.pitch if REP_AXIS == "pitch" else self.tilt.roll

    def stats(self) -> dict:
        ang = self.angle()
        span = self.times[-1] - self.times[0] if len(self.times) > 1 else 0
        return {
            "connected": self.connected,
            "packets": self.packets,
            "samples": self.samples,
            "dropped_packets": self.dropped,
            "resets": self.resets,
            "last_seq": self.last_seq,
            "last_seen_ms": self.last_seen,
            "sample_rate_hz": round((len(self.times) - 1) * 1e6 / span, 2) if span else None,
            "pitch_deg": round(self.tilt.pitch, 2) if self.tilt.pitch is not None else None,
            "roll_deg": round(self.tilt.roll, 2) if self.tilt.roll is not None else None,
            "rep_axis": REP_AXIS,
            "angle_deg": round(ang, 2) if ang is not None else None,
            "delta_deg": round(diff(ang, self.reps.neutral), 2) if ang is not None and self.reps.neutral is not None else None,
            "enter_deg": ENTER_DEG,
            "exit_deg": EXIT_DEG,
            "attempts": self.reps.attempts,
            "rep_neutral_deg": round(self.reps.neutral, 2) if self.reps.neutral is not None else None,
            "last_rep": self.last_rep,
            "game_rep_count": len(self.game_reps),
            "last_game_rep": self.game_reps[-1] if self.game_reps else None,
            "load": round(self.load, 3) if self.load is not None else None,
            "load_raw": self.load_raw,
            "load_offset": self.load_offset,
            "level": self.level,
            "adapt": ADAPT,
            "raw_log": str(self.path),
        }


devices: dict[str, Device] = {}
invalid_packets = 0
live_clients: set[WebSocket] = set()
game_clients: dict[WebSocket, str | None] = {}  # web build of the game (browsers can't receive UDP) -> its patient's device (None = lab: all)
watchers: dict[WebSocket, tuple[str | None, int]] = {}  # doctor/patient web pages watching one patient live (/ws/watch/{patient_id}) -> (device, patient)
router = APIRouter()
_verified: set[tuple[str, str]] = set()  # (device_id, sha256(key)) already checked against devices.key_hash; skips argon2 per batch


class Unauthorized(Exception):
    pass


_rejected: dict[tuple[str, str], float] = {}  # (device_id, sha256(key)) -> monotonic time it failed; re-hashed after 10 s
_hashing = asyncio.Semaphore(2)  # argon2 is CPU + 64 MB per check: cap concurrent checks so a wrong-key flood can't eat the threadpool


async def device_key_ok(device_id: str, key: str | None) -> bool:
    """Platform mode (DB configured): X-Device-Key must match the registered hash. Lab mode: always ok.
    argon2 + DB run in a worker thread, never on the event loop, so a flood of wrong keys queues here instead of stalling the
    live streams; a key that just failed is refused without re-hashing. A verified key skips all of it."""
    if db.SessionLocal is None:
        return True
    if not key:
        return False
    tag = (device_id, hashlib.sha256(key.encode()).hexdigest())
    if tag in _verified:
        return True
    if time.monotonic() - _rejected.get(tag, -1e9) < 10.0:
        return False
    async with _hashing:
        ok = await anyio.to_thread.run_sync(_check_key, device_id, key)
    if ok:
        _verified.add(tag)
    else:
        if len(_rejected) > 10_000:  # ponytail: crude memory bound; per-IP rate limit at the proxy if floods are real
            _rejected.clear()
        _rejected[tag] = time.monotonic()
    return ok


def _check_key(device_id: str, key: str) -> bool:
    with db.SessionLocal() as s:
        kh = s.scalar(select(m.Device.key_hash).where(m.Device.id == device_id))
    try:
        ok = bool(kh) and verify_secret(key, kh)
    except Exception:
        return False
    return ok


def _iso(o):
    """json default: datetimes as ISO 8601 with 'T' (str() gives a space, which Safari's Date() rejects)."""
    return o.isoformat() if hasattr(o, "isoformat") else str(o)


async def _push(match, msg: dict):
    text = json.dumps(msg, default=_iso)
    for ws, w in list(watchers.items()):
        if match(w):
            try:
                await ws.send_text(text)
            except Exception:
                watchers.pop(ws, None)


async def notify(device_id: str, msg: dict):
    """Push one JSON event to every page watching this device."""
    await _push(lambda w: w[0] == device_id, msg)


async def notify_patient(patient_id: int, msg: dict, device_id: str | None = None):
    """Push to every page watching this patient (plan / device / session changes). device_id: the patient's device is now this one."""
    for ws, w in list(watchers.items()):
        if w[1] == patient_id and device_id is not None:
            watchers[ws] = (device_id, patient_id)
    await _push(lambda w: w[1] == patient_id, msg)


def _cookie_user(conn):
    return user_from_token(conn.cookies.get(get_settings().cookie_name))


def _staff(conn: HTTPConnection):
    """Live/ops views and device controls expose every patient's raw data: in platform mode only a logged-in doctor/admin. Lab mode stays open."""
    if db.SessionLocal is None:
        return
    u = _cookie_user(conn)
    if u is None:
        raise HTTPException(401, "not logged in")
    if u.role not in ("doctor", "admin"):
        raise HTTPException(403, "forbidden")


STAFF = [Depends(_staff)]


def _device_for(conn: HTTPConnection, device_id: str) -> str:
    """The game (patient login) acts only on the device bound to that patient, whatever id it sends (it hardcodes one).
    Doctor/admin: the id in the URL. Lab mode: open."""
    if db.SessionLocal is None:
        return device_id
    u = _cookie_user(conn)
    if u is None:
        raise HTTPException(401, "not logged in")
    if u.role == "patient":
        with db.SessionLocal() as s:
            did = bindings.device_of(s, u.id)
        if did is None:
            raise HTTPException(409, "no device bound to this patient")
        return did
    if u.role not in ("doctor", "admin"):
        raise HTTPException(403, "forbidden")
    return device_id


def map_level(target: int, level: int, allowed: list[int]) -> int:
    """Fit the policy's next level into the doctor's allowed levels: going up -> nearest allowed >= target, else the lowest
    allowed (wrap); going down -> nearest allowed <= target, else the lowest."""
    allowed = sorted(allowed)
    if not allowed or target in allowed:
        return target
    if target >= level or (level == N_LEVELS and target == 1):
        return next((a for a in allowed if a >= target), allowed[0])
    return next((a for a in reversed(allowed) if a <= target), allowed[0])


async def ingest(raw: str | bytes, via_ws: bool = False, key: str | None = None) -> Batch:
    global invalid_packets
    try:
        batch = Batch.model_validate_json(raw)
    except ValidationError:
        invalid_packets += 1
        raise
    if not await device_key_ok(batch.device_id, key):
        raise Unauthorized
    received_ms = int(time.time() * 1000)
    dev = devices.get(batch.device_id) or devices.setdefault(batch.device_id, Device(batch.device_id))
    dev.update(batch, received_ms)
    dev.connected = dev.connected or via_ws
    dev.log.write(json.dumps({"server_time_ms": received_ms, **batch.model_dump()}) + "\n")
    game_msg = json.dumps(send_to_game(dev))
    for ws, did in list(game_clients.items()):
        if did is not None and did != batch.device_id:
            continue
        try:
            await ws.send_text(game_msg)
        except Exception:
            game_clients.pop(ws, None)

    if watchers:
        await notify(batch.device_id, {"type": "tilt", "t": received_ms, "pitch": round(dev.tilt.pitch, 2), "roll": round(dev.tilt.roll, 2),
                                       "load": round(dev.load, 3) if dev.load is not None else None})
    msg = json.dumps({"device_id": batch.device_id, "samples": batch.model_dump()["samples"], "stats": dev.stats()})
    # ponytail: sequential sends; a stalled viewer delays ingestion. Move to per-client queues if that bites.
    for ws in list(live_clients):
        try:
            await ws.send_text(msg)
        except Exception:
            live_clients.discard(ws)
    return batch


def send_to_game(dev: Device):
    # Latest tilt only: the game keeps just the newest packet per frame anyway.
    # trunk_lean = 0: no trunk IMU yet, so the game's posture warning stays off (no compensation claims).
    pitch, roll = dev.tilt.pitch, dev.tilt.roll
    msg = {"pitch": round(-pitch if FLIP_PITCH else pitch, 2), "roll": round(-roll if FLIP_ROLL else roll, 2), "trunk_lean": 0.0}
    if dev.load is not None:
        msg["load"] = round(dev.load, 3)
    try:
        game_sock.sendto(json.dumps(msg).encode(), GAME_ADDR)
    except OSError:
        pass  # game not running must never break ingestion
    return msg


@router.websocket("/ws/imu")
async def imu_stream(ws: WebSocket):
    await ws.accept()
    dev = None
    try:
        while True:
            try:
                batch = await ingest(await ws.receive_text(), via_ws=True, key=ws.headers.get("x-device-key"))
            except ValidationError as e:
                await ws.send_json({"error": e.errors(include_url=False, include_context=False, include_input=False)})
                continue
            except Unauthorized:
                await ws.send_json({"error": "unauthorized"})
                await ws.close(1008)
                return
            dev = devices[batch.device_id]
            dev.ws = ws
    except WebSocketDisconnect:
        pass
    finally:
        if dev:
            dev.connected = False
            if dev.ws is ws:
                dev.ws = None


@router.post("/api/imu")
async def imu_post(request: Request):
    try:
        batch = await ingest(await request.body(), key=request.headers.get("x-device-key"))
    except ValidationError as e:
        raise HTTPException(422, e.errors(include_url=False, include_context=False, include_input=False))
    except Unauthorized:
        raise HTTPException(401, "unauthorized")
    return {"ok": True, "samples": len(batch.samples)}


class GameEvent(BaseModel):
    device_id: str = Field(min_length=1, max_length=64, pattern=r"^[A-Za-z0-9_-]+$")
    level: int = Field(ge=1, le=9)  # the game's level, 1-9 (one task each)
    task: str = Field(max_length=100, pattern=r"^[^\x00]*$")  # Postgres text cannot hold NUL
    rep: int = Field(ge=0, le=100_000)  # repetition number within the level, as the game counts it
    reps_required: int = Field(default=3, ge=1, le=50)  # reps that finish a level
    duration_s: float = Field(gt=0, le=600)  # game-measured rep duration; window = the last duration_s before this event
    mode: Literal["normal", "load"] = "normal"  # "load": load cell level. Stored (n_reps, peak force) but no IMU features/quality/adaptation
    peak_load_kg: float | None = Field(default=None, ge=0, le=1000)  # game-measured peak force; else the server's own peak over the rep window


_REP_COLS = ("level", "task", "rep", "duration_s", "pitch_range_deg", "roll_range_deg", "peak_speed_dps", "speed_peaks", "peak_load_kg", "quality",
             "timing_score", "smoothness_score", "level_quality", "next_level")


async def _store_rep(patient_id: int, device_id: str, raw_file: str, rep: dict):
    """Save a rep in the patient's open session; a rep with no open session opens one, and the patient's pages hear about it."""
    with db.SessionLocal() as s:
        opened = bindings.open_session(s, patient_id) is None
        sess = bindings.ensure_session(s, patient_id, device_id, raw_file)
        s.add(m.Rep(session_id=sess.id, **{k: rep[k] for k in _REP_COLS}))
        s.commit()
        info = {"type": "session", "open": True, "id": sess.id, "started_at": sess.started_at}
    if opened:
        await notify_patient(patient_id, info)


@router.post("/api/game_event")
async def game_event(ev: GameEvent, request: Request):
    """The game finished a rep. Pair it with the sensor features over that rep's time window.
    With a patient login cookie (platform mode) the rep is also stored in the patient's open session and the plan applies."""
    user = _cookie_user(request) if db.SessionLocal is not None else None
    patient = user if user and user.role == "patient" else None
    if patient is None:
        _staff(request)  # platform mode: anonymous reps would poison the device's quality baseline and level decision. Lab mode: open.
    plan = None
    if patient:
        with db.SessionLocal() as s:
            did = bindings.device_of(s, patient.id)
            plan = s.get(m.Plan, patient.id)
        if did is None:
            raise HTTPException(409, "no device bound to this patient")
        ev.device_id = did
    adapt = plan.adapt_on if plan else ADAPT
    dev = devices.get(ev.device_id)
    if dev is None:
        raise HTTPException(404, "unknown device")
    now = int(time.time() * 1000)
    loads = [v for t, v in dev.load_buf if now - ev.duration_s * 1000 <= t <= now]
    # Strict split: force is recorded only for load cell levels, IMU features only for IMU levels (even if both sensors are streaming).
    peak = ev.peak_load_kg if ev.peak_load_kg is not None else (max(loads) if loads else None)  # None: no load cell data
    base = {"game_rep": len(dev.game_reps) + 1, "level": ev.level, "task": ev.task, "rep": ev.rep, "duration_s": round(ev.duration_s, 2),
            "peak_load_kg": round(peak, 3) if peak is not None and ev.mode == "load" else None}
    if ev.mode == "load":
        # Load cell levels have no IMU movement to score: keep the rep (count + force) and the buzz, skip quality and level adaptation.
        rep = {**base, "pitch_range_deg": None, "roll_range_deg": None, "peak_speed_dps": None, "speed_peaks": None, "quality": None,
               "timing_score": None, "smoothness_score": None, "level_quality": None, "next_level": None}
        dev.game_log.write(json.dumps({"server_time_ms": now, "mode": "load", **rep}) + "\n")
        if patient:
            await _store_rep(patient.id, ev.device_id, str(dev.path), rep)
        await notify(ev.device_id, {"type": "rep", "ts": now, **rep})
        await buzz(dev)
        return {"ok": True, **rep}
    win = [b for b in dev.buf if now - ev.duration_s * 1000 <= b[0] <= now]
    rep = {**base, **window_features([b[1] for b in win], [b[2] for b in win], [b[3] for b in win])}
    # No IMU samples in the window (wristband silent): nothing measured, so no score. Otherwise smoothness reads 100 from 0 speed peaks.
    q = score(rep, dev.game_reps) if rep["samples"] >= 2 else None
    rep.update(q or {"quality": None, "timing_score": None, "smoothness_score": None})
    dev.level = ev.level
    if ev.rep == 1:
        dev.run = []  # a new play of this level starts
    dev.run.append(rep)
    rep["level_quality"] = level_quality(dev.run)
    rep["next_level"] = None  # only decided when the level's last rep is done
    if ev.rep >= ev.reps_required:
        rep["next_level"] = next_level(ev.level, rep["level_quality"]) if adapt else ev.level % N_LEVELS + 1
        if plan:
            rep["next_level"] = map_level(rep["next_level"], ev.level, plan.levels_allowed)
        # What the game needs to explain the decision to the player:
        rep["scored_reps"] = sum(1 for r in dev.run if r["quality"] is not None)
        rep["q_up"], rep["q_down"], rep["adapt"] = Q_UP, Q_DOWN, adapt
    dev.game_reps.append(rep)
    dev.game_log.write(json.dumps({"server_time_ms": now, **rep}) + "\n")
    if patient:
        await _store_rep(patient.id, ev.device_id, str(dev.path), rep)
    await notify(ev.device_id, {"type": "rep", "ts": now, **rep})
    await buzz(dev)
    return {"ok": True, **rep}


async def buzz(dev: Device):
    """Haptic cue: the wearable buzzes (firmware: REP_BUZZ_MS). A dead socket must not fail the caller."""
    if dev.ws is not None:
        try:
            await dev.ws.send_text('{"event":"rep_done"}')
        except Exception:
            dev.ws = None


@router.post("/api/rep_done/{device_id}")
async def rep_done(device_id: str, request: Request):
    """Buzz only, no scoring or adaptation (older load cell game builds)."""
    dev = devices.get(_device_for(request, device_id))
    if dev is None:
        raise HTTPException(404, "unknown device")
    await buzz(dev)
    return {"ok": True}


@router.post("/api/tare_load/{device_id}")
def tare_load(device_id: str, request: Request):
    """Load cell zero: the current reading becomes 0 kg. Call with the cell unloaded. The game calls this as the patient."""
    dev = devices.get(_device_for(request, device_id))
    if dev is None or dev.load_raw is None:
        raise HTTPException(404, "no load data from that device yet")
    dev.load_offset = dev.load_raw
    dev.load = 0.0
    # Logged next to the game reps so the session replay can turn raw counts back into kg (raw file stays as received).
    dev.game_log.write(json.dumps({"server_time_ms": int(time.time() * 1000), "event": "tare_load", "offset_counts": dev.load_offset}) + "\n")
    return {"ok": True, "offset_counts": dev.load_offset}


@router.post("/api/zero/{device_id}", dependencies=STAFF)
def zero(device_id: str):
    """Calibrate: the current pose becomes the neutral for rep detection. Hold the arm at rest first."""
    dev = devices.get(device_id)
    if dev is None or dev.tilt.pitch is None:
        raise HTTPException(404, "no data from that device yet")
    angle = dev.angle()
    dev.reps.zero(angle)
    return {"ok": True, "neutral_deg": round(angle, 2)}


@router.post("/api/reps/reset/{device_id}", dependencies=STAFF)
def reset_reps(device_id: str):
    """Zero the rep counter, keep the neutral."""
    dev = devices.get(device_id)
    if dev is None:
        raise HTTPException(404, "unknown device")
    neutral = dev.reps.neutral
    dev.reps, dev.last_rep = WristReps(), None
    dev.reps.neutral = neutral
    dev.game_reps.clear()
    dev.run = []
    return {"ok": True}


@router.post("/api/adapt/{mode}", dependencies=STAFF)
def set_adapt(mode: str):
    """Turn quality-driven level choice on or off (off = always go to the next level; quality is still computed)."""
    global ADAPT
    if mode not in ("on", "off"):
        raise HTTPException(422, "mode must be on or off")
    ADAPT = mode == "on"
    return {"ok": True, "adapt": ADAPT}


@router.get("/api/session", dependencies=STAFF)
def session():
    """Per-device session summary from the game reps so far, plus link health."""
    out = {}
    for k, d in devices.items():
        tasks = {}
        for r in d.game_reps:
            t = tasks.setdefault(r["task"], [])
            t.append(r)
        mean = lambda xs: round(sum(xs) / len(xs), 2) if xs else None  # noqa: E731
        qs = [r["quality"] for r in d.game_reps if r["quality"] is not None]
        out[k] = {
            "game_reps": len(d.game_reps),
            "mean_quality": mean(qs),
            "level": d.level,
            "tasks": {
                name: {
                    "reps": len(rs),
                    "mean_duration_s": mean([r["duration_s"] for r in rs]),
                    "mean_roll_range_deg": mean([r["roll_range_deg"] for r in rs]),
                    "mean_pitch_range_deg": mean([r["pitch_range_deg"] for r in rs]),
                    "mean_speed_peaks": mean([r["speed_peaks"] for r in rs]),
                    "mean_quality": mean([r["quality"] for r in rs if r["quality"] is not None]),
                }
                for name, rs in tasks.items()
            },
            "link": {k2: d.stats()[k2] for k2 in ("samples", "dropped_packets", "resets", "sample_rate_hz")},
            "reps": d.game_reps,
        }
    return out


@router.post("/api/axis/{axis}", dependencies=STAFF)
def set_axis(axis: str):
    """Switch the rep channel for all devices. Neutral is cleared (re-set on stillness or Zero)."""
    global REP_AXIS
    if axis not in ("roll", "pitch"):
        raise HTTPException(422, "axis must be roll or pitch")
    REP_AXIS = axis
    for dev in devices.values():
        dev.reps, dev.last_rep = WristReps(), None
    return {"ok": True, "axis": axis}


@router.get("/api/status", dependencies=STAFF)
def status():
    return {
        "server_time_ms": int(time.time() * 1000),
        "invalid_packets": invalid_packets,
        "devices": {k: d.stats() for k, d in devices.items()},
    }


@router.websocket("/ws/live", dependencies=STAFF)
async def live(ws: WebSocket):
    await ws.accept()
    live_clients.add(ws)
    try:
        while True:
            await ws.receive_text()  # keep open; viewers don't send anything meaningful
    except WebSocketDisconnect:
        live_clients.discard(ws)


@router.websocket("/ws/game")
async def game_feed(ws: WebSocket):
    await ws.accept()
    did = None
    if db.SessionLocal is not None:  # platform mode: a patient only gets their own device's stream
        user = _cookie_user(ws)
        if user is None or user.role != "patient":
            await ws.close(1008)
            return
        with db.SessionLocal() as s:
            did = bindings.device_of(s, user.id)
        if did is None:
            await ws.close(1008)
            return
    game_clients[ws] = did
    try:
        while True:
            await ws.receive_text()
    except WebSocketDisconnect:
        game_clients.pop(ws, None)


@router.websocket("/ws/watch/{patient_id}")
async def watch(ws: WebSocket, patient_id: int):
    """Live view of one patient for their own page or their doctor's: a hello snapshot, then tilt / rep / session events."""
    if db.SessionLocal is None:  # lab mode has no patients
        await ws.close(1008)
        return
    user = _cookie_user(ws)
    with db.SessionLocal() as s:
        doc = s.scalar(select(m.Patient.doctor_id).where(m.Patient.user_id == patient_id))
        ok = user is not None and (user.role == "admin" or (user.role == "patient" and user.id == patient_id) or (user.role == "doctor" and doc == user.id))
        if not ok:
            await ws.close(1008)
            return
        did = bindings.device_of(s, patient_id)  # None until the admin binds a wristband; plan/device events still arrive
        sess = bindings.open_session(s, patient_id)
        reps = list(s.scalars(select(m.Rep).where(m.Rep.session_id == sess.id).order_by(m.Rep.ts, m.Rep.id))) if sess else []
        hello = {"type": "hello", "device_id": did,
                 "session": {"id": sess.id, "started_at": sess.started_at} if sess else None,
                 "reps": [RepOut.model_validate(r, from_attributes=True).model_dump() for r in reps]}
    await ws.accept()
    await ws.send_text(json.dumps(hello, default=_iso))
    watchers[ws] = (did, patient_id)
    try:
        while True:
            # The only thing a page sends: "typing" while its message box is being written in; relayed to the other pages on this thread.
            if await ws.receive_text() == "typing" and user.role != "admin":
                text = json.dumps({"type": "typing", "user": user.id, "name": user.name})
                for o, w in list(watchers.items()):
                    if o is not ws and w[1] == patient_id:
                        try:
                            await o.send_text(text)
                        except Exception:
                            watchers.pop(o, None)
    except WebSocketDisconnect:
        watchers.pop(ws, None)
