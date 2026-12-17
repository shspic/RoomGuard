"""单进程私网转发。一次性票据不进 URL，不保存音频，不向监测端发送麦克风指令。"""
import asyncio
import hashlib
import json
import secrets
import struct
import time
from dataclasses import dataclass, field
from uuid import UUID, uuid4, uuid5

import psycopg
from fastapi import APIRouter, Request, WebSocket, WebSocketDisconnect
from psycopg_pool import PoolTimeout, TooManyRequests
from pydantic import Field

from .auth.security import Rejected, current, event, session_credentials
from .devices.routes import device_missing, mobile_user, verified_device
from .devices.schemas import DeviceProof

router = APIRouter()
HEADER = struct.Struct(">4sIQQ")
MAX_VIEWERS = 4


class Publish(DeviceProof):
    role_version: int = Field(ge=0, strict=True)
    publication: str | None = Field(default=None, pattern="^[A-Za-z0-9_-]{22}$")


@dataclass(frozen=True)
class Grant:
    account: UUID
    device: UUID
    version: int
    installation: UUID
    token_hash: bytes = field(repr=False)
    publish: bool
    stream: UUID
    expires: float = field(default_factory=lambda: time.monotonic() + 12)

    @property
    def controller(self):
        return self.account, self.installation


@dataclass(eq=False)
class Viewer:
    grant: Grant
    queue: asyncio.Queue = field(default_factory=lambda: asyncio.Queue(6))
    closed: bool = False
    reason: int = 4409
    peer: str = field(default_factory=lambda: uuid4().hex)
    signals: asyncio.Queue = field(default_factory=lambda: asyncio.Queue(8))

    def end(self):
        self.closed = True
        while not self.queue.empty():
            self.queue.get_nowait()
        self.queue.put_nowait(None)


@dataclass(eq=False)
class Source:
    grant: Grant
    viewers: set[Viewer] = field(default_factory=set)
    rtc: bool = False
    signals: asyncio.Queue = field(default_factory=lambda: asyncio.Queue(32))


class Hub:
    """所有名额变动只在同一事件循环内同步完成，数据库调用放在工作线程。"""

    def __init__(self):
        self.sources: dict[UUID, Source] = {}
        self.controllers: dict[tuple, Viewer] = {}
        self.offers: dict[bytes, Grant] = {}

    def issue(self, grant: Grant):
        now = time.monotonic()
        for key, old in list(self.offers.items()):
            if old.expires <= now or (old.token_hash == grant.token_hash and old.publish == grant.publish):
                self.offers.pop(key)
        if len(self.offers) >= 512:
            raise Rejected(429, "busy", "连接请求过多，请稍后再试")
        ticket = secrets.token_urlsafe(32)
        self.offers[hashlib.sha256(ticket.encode()).digest()] = grant
        return {"ticket": ticket, "stream": grant.stream, "expires_in": 12}

    def remove(self, source, viewer):
        source.viewers.discard(viewer)
        if self.controllers.get(viewer.grant.controller) is viewer:
            self.controllers.pop(viewer.grant.controller)
        viewer.end()

    def join(self, grant: Grant):
        source = self.sources.get(grant.device)
        if not source or source.grant.stream != grant.stream or source.grant.version != grant.version:
            raise Closed(4404)
        old = self.controllers.get(grant.controller)
        if len(source.viewers) >= MAX_VIEWERS and old not in source.viewers:
            raise Closed(4429)
        if old:
            self.remove(self.sources[old.grant.device], old)
        viewer = Viewer(grant)
        source.viewers.add(viewer)
        self.controllers[grant.controller] = viewer
        return source, viewer


class Closed(Exception):
    def __init__(self, code):
        self.code = code


def authorize(request, device, proof):
    with request.app.state.pool.connection() as db:
        if proof:
            user = mobile_user(db, request)
            bound = verified_device(db, user, device, proof)
            if bound["role"] != "monitor" or proof.role_version != bound["role_version"]:
                raise Rejected(409, "role_changed", "请在原机确认监测角色")
        else:
            user = current(db, request)
            if user["client"] == "mobile" and not db.execute("""SELECT 1 FROM devices
                WHERE account_id=%s AND installation_id=%s AND paired_at IS NOT NULL
                  AND revoked_at IS NULL AND role='controller'""", (user["id"], user["device_id"])).fetchone():
                raise Rejected(403, "controller_required", "请在本机确认配对并选择主控角色")
            bound = db.execute("""SELECT role_version FROM devices
                WHERE id=%s AND account_id=%s AND role='monitor'
                AND paired_at IS NOT NULL AND revoked_at IS NULL""",
                               (device, user["id"])).fetchone()
            if not bound:
                raise device_missing()
        return user["id"], device, bound["role_version"], user["device_id"], user["token_hash"]


@router.post("/api/v1/devices/{device_id}/publishers")
async def publisher(device_id: UUID, body: Publish, request: Request):
    identity = await asyncio.to_thread(authorize, request, device_id, body)
    # 一次本机传输授权只对应一个随机标识，跨短断线不变。票据仍逐次签发和核销。
    stream = uuid5(device_id, f"{body.role_version}:{body.publication}") if body.publication else uuid4()
    return request.app.state.hub.issue(Grant(*identity, True, stream))


@router.post("/api/v1/devices/{device_id}/listeners")
async def listener(device_id: UUID, request: Request):
    if request.headers.get("origin") != request.app.state.settings.origin and not request.headers.get("authorization"):
        raise Rejected(403, "invalid_origin", "请从同源主控发起收听")
    identity = await asyncio.to_thread(authorize, request, device_id, None)
    hub = request.app.state.hub
    source = hub.sources.get(device_id)
    if not source or source.grant.version != identity[2]:
        raise Rejected(409, "no_stream", "手机未开放在线传输，请在本机检查监测和传输开关")
    grant = Grant(*identity, False, source.grant.stream)
    if len(source.viewers) >= MAX_VIEWERS and hub.controllers.get(grant.controller) not in source.viewers:
        raise Rejected(409, "listener_limit", "该设备已有四个主控收听，请稍后再试")
    return {**hub.issue(grant), "transport": "rtc" if source.rtc else "wss"}


def allowed(pool, source: Grant, listener: Grant | None = None, *, audit=False):
    # 权限复核覆盖音源及接收会话。撤销后不再从待发队列取出音频。
    with pool.connection() as db:
        row = db.execute("""
            SELECT 1 FROM devices d JOIN accounts a ON a.id=d.account_id
            JOIN auth_sessions m ON m.account_id=a.id AND m.token_hash=%s
            JOIN auth_sessions r ON r.account_id=a.id AND r.token_hash=%s
            WHERE d.id=%s AND a.id=%s AND a.enabled AND d.role='monitor' AND d.role_version=%s
              AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL AND d.device_key_hash IS NOT NULL
              AND m.client='mobile' AND d.installation_id=m.device_id
              AND m.revoked_at IS NULL AND m.expires_at>clock_timestamp()
              AND r.revoked_at IS NULL AND r.expires_at>clock_timestamp()
              AND (r.client='web' OR %s OR EXISTS (SELECT 1 FROM devices ctl
                   WHERE ctl.account_id=a.id AND ctl.installation_id=r.device_id AND ctl.role='controller'
                     AND ctl.revoked_at IS NULL AND ctl.paired_at IS NOT NULL))
        """, (source.token_hash, (listener or source).token_hash, source.device,
              source.account, source.version, listener is None)).fetchone()
        if row and audit:
            event(db, "listen_granted" if listener else "publish_granted", source.account, source.account)
            if listener:
                db.execute("""INSERT INTO playback_bindings(stream,device_id,viewer) VALUES (%s,%s,%s)
                              ON CONFLICT DO NOTHING""", (source.stream, source.device, listener.token_hash))
        return bool(row)


async def require_active(ws, source, viewer=None, audit=False):
    if not await asyncio.to_thread(allowed, ws.app.state.pool, source.grant,
                                   viewer.grant if viewer else None, audit=audit):
        raise Closed(4401)
    if viewer and viewer.closed:
        raise Closed(viewer.reason)


def parse_frame(data, last_seq, cursor):
    if not data or not HEADER.size < len(data) <= HEADER.size + 3200 or len(data) % 2:
        raise Closed(4400)
    tag, seq, at, offset = HEADER.unpack_from(data)
    if (tag != b"RG01" or seq <= last_seq or offset < cursor or offset > 2**53-1
            or abs(at - time.time()*1000) > 10000):
        raise Closed(4400)
    return seq, offset + (len(data)-HEADER.size)//2


async def upstream(ws, source):
    last_seq = cursor = 0
    count = -1
    while True:
        await require_active(ws, source)
        if count != len(source.viewers):
            count = len(source.viewers)
            await asyncio.wait_for(ws.send_json({"type": "demand", "count": count}), 2)
        try:
            message = await asyncio.wait_for(ws.receive(), .4)
        except TimeoutError:
            continue
        if message["type"] == "websocket.disconnect":
            return message.get("code", 1000)
        data = message.get("bytes")
        last_seq, cursor = parse_frame(data, last_seq, cursor)
        for viewer in source.viewers:
            if viewer.queue.full():
                viewer.queue.get_nowait()
            viewer.queue.put_nowait(data)
        await asyncio.wait_for(ws.send_json({"type": "ack", "seq": last_seq}), 2)


async def downstream(ws, source, viewer):
    while not viewer.closed:
        try:
            payload = await asyncio.wait_for(viewer.queue.get(), .5)
        except TimeoutError:
            await require_active(ws, source, viewer)
            continue
        if payload is None:
            break
        await require_active(ws, source, viewer)
        await asyncio.wait_for(ws.send_bytes(payload), 1)
    raise Closed(viewer.reason)


async def watch(ws, source, viewer):
    sending = asyncio.create_task(downstream(ws, source, viewer))
    receive = asyncio.create_task(ws.receive())
    try:
        done, _ = await asyncio.wait([sending, receive], return_when=asyncio.FIRST_COMPLETED)
        if sending in done:
            sending.result()
        if receive.result()["type"] != "websocket.disconnect":
            raise Closed(4400)
    finally:
        sending.cancel()
        receive.cancel()
        await asyncio.gather(sending, receive, return_exceptions=True)


async def signal(ws, source, viewer=None):
    # 音频直接通过 WebRTC 数据通道传送。信令按席位路由，短租期要求双方持续获准。
    known = set()
    sender = viewer or source
    lease = 0
    while True:
        await require_active(ws, source, viewer)
        if viewer is None:
            peers = {entry.peer for entry in source.viewers}
            for peer in known - peers:
                await ws.send_json({"type": "left", "peer": peer})
            for peer in peers - known:
                await ws.send_json({"type": "join", "peer": peer})
            known = peers
        while not sender.signals.empty():
            await asyncio.wait_for(ws.send_json(sender.signals.get_nowait()), 1)
        if time.monotonic() >= lease:
            await ws.send_json({"type": "lease"})
            lease = time.monotonic() + 1
        try:
            packet = await asyncio.wait_for(ws.receive(), .25)
        except TimeoutError:
            continue
        if packet["type"] == "websocket.disconnect":
            return packet.get("code", 1000)
        raw = packet.get("text") or ""
        if not 1 <= len(raw) <= 4000:
            raise Closed(4400)
        try:
            msg = json.loads(raw)
        except (ValueError, RecursionError):
            raise Closed(4400)
        expected = "answer" if viewer else "offer"
        if not isinstance(msg, dict) or msg.get("type") != expected:
            raise Closed(4400)
        target = source if viewer else next((v for v in source.viewers if v.peer == msg.get("peer")), None)
        if not target:
            continue
        sdp = msg.get("sdp")
        if (not isinstance(sdp, str) or "m=application " not in sdp or "a=fingerprint:" not in sdp
                or "m=audio " in sdp or "m=video " in sdp or target.signals.full()):
            raise Closed(4400)
        target.signals.put_nowait({"type": expected, "peer": viewer.peer if viewer else target.peer, "sdp": sdp})


@router.websocket("/ws/v1/rtc")
@router.websocket("/ws/v1/media")
async def media(ws: WebSocket):
    hub = ws.app.state.hub
    if ws.url.query or ws.headers.get("origin") not in (None, ws.app.state.settings.origin):
        await ws.close(4403)
        return
    await ws.accept()
    reason = 1000
    try:
        message = await asyncio.wait_for(ws.receive(), 5)
        ticket = message.get("text", "")
        if not ticket or len(ticket) != 43:
            raise Closed(4401)
        key = hashlib.sha256(ticket.encode()).digest()
        grant = hub.offers.pop(key, None)
        if not grant or time.monotonic() >= grant.expires:
            raise Closed(4401)
        client, digest = session_credentials(ws)
        if digest != grant.token_hash or (client == "web" and ws.headers.get("origin") is None):
            raise Closed(4401)
        if client != "mobile" and grant.publish:
            raise Closed(4403)
        ready = {"type": "ready", "stream": str(grant.stream), "rate": 16000, "format": "s16le"}
        rtc = ws.url.path == "/ws/v1/rtc"
        if grant.publish:
            source = Source(grant, rtc=rtc)
            await require_active(ws, source, audit=True)
            if grant.device in hub.sources:
                raise Closed(4409)
            hub.sources[grant.device] = source
            interrupted = True
            try:
                await ws.send_json(ready)
                code = await signal(ws, source) if rtc else await upstream(ws, source)
                interrupted = code not in (1000, 1001, 4400, 4401, 4403)
            except Closed:
                interrupted = False
                raise
            finally:
                hub.sources.pop(grant.device, None)
                for viewer in list(source.viewers):
                    if interrupted:
                        viewer.reason = 1013
                    hub.remove(source, viewer)
        else:
            source = hub.sources.get(grant.device)
            if not source or grant.stream != source.grant.stream:
                raise Closed(4404)
            if source.rtc != rtc:
                raise Closed(4400)
            provisional = Viewer(grant)
            await require_active(ws, source, provisional, audit=True)
            source, viewer = hub.join(grant)
            try:
                await ws.send_json(ready)
                if rtc:
                    await signal(ws, source, viewer)
                else:
                    await watch(ws, source, viewer)
            finally:
                hub.remove(source, viewer)
    except Closed as error:
        reason = error.code
    except Rejected:
        reason = 4401
    except (TimeoutError, psycopg.Error, PoolTimeout, TooManyRequests):
        reason = 1013
    except (WebSocketDisconnect, OSError):
        return
    finally:
        try:
            await ws.close(reason)
        except (RuntimeError, WebSocketDisconnect, OSError):
            pass
