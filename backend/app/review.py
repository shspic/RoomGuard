"""主控按时段申请，原机逐次许可。只在内存中短暂保留已许可范围的 WAV。"""
import asyncio
import secrets
import struct
import threading
import time
from dataclasses import dataclass, field
from uuid import UUID, uuid4

from fastapi import APIRouter, Request, Response
from pydantic import Field, SecretStr

from .auth.schemas import Confirm
from .auth.security import Rejected, current, event
from .devices.routes import mobile_user, verified_device
from .devices.schemas import DeviceProof
from .health import owned

router = APIRouter(prefix="/api/v1/devices/{device_id}/reviews", tags=["原机取件"])


class Window(Confirm):
    start_ms: int = Field(gt=0, lt=2**51, strict=True)
    end_ms: int = Field(gt=0, lt=2**51, strict=True)


@dataclass
class Exchange:
    device: UUID
    owner: UUID
    actor: bytes = field(repr=False)
    role: int
    start: int
    end: int
    identity: UUID = field(default_factory=uuid4)
    expires: int = field(default_factory=lambda: int(time.time()*1000)+300000)
    data: dict = field(default_factory=dict, repr=False)
    done: bool = False

    def view(self):
        return {"id": self.identity, "start_ms": self.start, "end_ms": self.end, "expires_ms": self.expires,
                "complete": self.done, "clips": [{"id": k, "start_ms": v[0]} for k, v in self.data.items()]}


class Exchanges:
    def __init__(self):
        self.items = {}
        self.lock = threading.Lock()
        self.readers = asyncio.Semaphore(2)

    def expire(self):
        with self.lock:
            for k, item in list(self.items.items()):
                if item.expires <= time.time()*1000:
                    self.items.pop(k)


def lookup(db, request, user, device, identity, phone=False):
    box = request.app.state.exchanges
    row = owned(db, user, device)
    with box.lock:
        item = box.items.get(identity)
    if (not item or item.device != device or item.owner != user["id"] or
            item.expires <= time.time()*1000 or item.role != row["role_version"] or
            (not phone and not secrets.compare_digest(item.actor, user["token_hash"])) or
            not db.execute("""SELECT 1 FROM auth_sessions WHERE token_hash=%s AND revoked_at IS NULL
                               AND expires_at>clock_timestamp()""", (item.actor,)).fetchone()):
        raise Rejected(404, "missing_exchange", "请求已失效，请核对两端账号、配对和期限")
    return item


@router.post("")
def open_request(device_id: UUID, body: Window, request: Request):
    if not 0 < body.end_ms-body.start_ms <= 3600000:
        raise Rejected(422, "range", "请选择一小时以内的时段")
    box = request.app.state.exchanges
    box.expire()
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        row = owned(db, user, device_id)
        if user["client"] != "web" or row["role"] != "monitor":
            raise Rejected(403, "web_required", "请从本人主控选择监测手机")
        item = Exchange(device_id, user["id"], user["token_hash"], row["role_version"], body.start_ms, body.end_ms)
        with box.lock:
            if len(box.items)>=32 or sum(v.owner==user["id"] for v in box.items.values())>=4:
                raise Rejected(429, "busy", "请先完成或取消既有取件请求")
            box.items[item.identity] = item
        event(db, "review_requested", user["id"])
        return item.view()


@router.post("/inbox")
def inbox(device_id: UUID, body: DeviceProof, request: Request):
    box = request.app.state.exchanges
    box.expire()
    with request.app.state.pool.connection() as db:
        user = mobile_user(db, request)
        device = verified_device(db, user, device_id, body)
        with box.lock:
            todo = [v for v in box.items.values() if v.device == device_id and v.owner == user["id"]
                    and v.role == device["role_version"] and not v.done]
        return {"items": [item.view() for item in todo if db.execute("""SELECT 1 FROM auth_sessions
                WHERE token_hash=%s AND revoked_at IS NULL AND expires_at>clock_timestamp()""", (item.actor,)).fetchone()]}


@router.get("/{identity}")
def details(device_id: UUID, identity: UUID, request: Request):
    with request.app.state.pool.connection() as db:
        item = lookup(db, request, current(db, request), device_id, identity)
        with request.app.state.exchanges.lock:
            return item.view()


@router.delete("/{identity}")
def cancel(device_id: UUID, identity: UUID, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        lookup(db, request, user, device_id, identity)
        box = request.app.state.exchanges
        with box.lock:
            box.items.pop(identity, None)
        event(db, "review_closed", user["id"])
        return {"closed": True}


@router.post("/{identity}/finish")
def finish(device_id: UUID, identity: UUID, body: DeviceProof, request: Request):
    with request.app.state.pool.connection() as db:
        user = mobile_user(db, request)
        verified_device(db, user, device_id, body)
        item = lookup(db, request, user, device_id, identity, True)
        with request.app.state.exchanges.lock:
            item.done = True
        event(db, "review_granted", user["id"])
        return {"complete": True}


def accept(request, device, identity, clip, start, size, data=None):
    key = request.headers.get("x-roomguard-device-key", "")
    if len(key)!=43:
        raise Rejected(403, "device_required", "需原机授权")
    with request.app.state.pool.connection() as db:
        user = mobile_user(db, request)
        verified_device(db, user, device, DeviceProof(device_key=SecretStr(key)))
        item = lookup(db, request, user, device, identity, True)
        if start < item.start or start*32 + size-44 > item.end*32:
            raise Rejected(403, "range", "超出主控申请范围")
        box = request.app.state.exchanges
        with box.lock:
            if box.items.get(identity) is not item or item.done or clip in item.data or len(item.data)>=100:
                raise Rejected(409, "closed", "申请已关闭或片段已接收")
            if sum(len(v[1]) for entry in box.items.values() for v in entry.data.values())+size > 128*1024*1024:
                raise Rejected(503, "busy", "取件缓冲已满，请先取回已有内容")
            if data is not None:
                item.data[clip] = (start, data)


@router.post("/{identity}/parts/{clip_id}/{start}")
async def upload(device_id: UUID, identity: UUID, clip_id: UUID, start: int, request: Request):
    size = request.headers.get("content-length", "")
    if not size.isdigit() or len(size)>8 or not 44<int(size)<=9600044 or int(size)%2:
        raise Rejected(422, "bad_audio", "片段长度无效")
    size = int(size)
    async with request.app.state.exchanges.readers:
        await asyncio.to_thread(accept, request, device_id, identity, clip_id, start, size)
        data = bytearray()
        async for part in request.stream():
            if len(data)+len(part)>size:
                raise Rejected(422, "bad_audio", "数据长度不符")
            data.extend(part)
        header = struct.pack("<4sI8sIHHIIHH4sI", b"RIFF", size-8, b"WAVEfmt ", 16, 1, 1,
                             16000, 32000, 2, 16, b"data", size-44)
        if len(data)!=size or data[:44]!=header:
            raise Rejected(422, "bad_audio", "需单声道 16 kHz PCM WAV")
        await asyncio.to_thread(accept, request, device_id, identity, clip_id, start, size, bytes(data))
    return {"id": clip_id}


@router.get("/{identity}/parts/{clip_id}")
def read(device_id: UUID, identity: UUID, clip_id: UUID, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        item = lookup(db, request, user, device_id, identity)
        if not item.done or clip_id not in item.data:
            raise Rejected(404, "pending", "请等待原机确认完成")
        event(db, "review_read", user["id"])
        return Response(item.data[clip_id][1], media_type="audio/wav")
