"""首期私网 WSS 音频中转，仅保留有界内存，不保存音频。"""
import asyncio
from contextlib import suppress
from dataclasses import dataclass, field
import hmac
import struct
import time
from uuid import UUID, uuid4

from fastapi import HTTPException, WebSocket
from pydantic import ValidationError
from starlette.websockets import WebSocketDisconnect

from .schemas import CommandAck, DeviceReport
from .store import digest

PACKET_BYTES = 656
SAMPLES = 320
SAMPLE_RATE = 16000


@dataclass(eq=False)
class Listener:
    queue: asyncio.Queue = field(default_factory=lambda: asyncio.Queue(maxsize=50))
    closed: bool = False

    def end(self, reason):
        if self.closed:
            return
        self.closed = True
        while not self.queue.empty():
            self.queue.get_nowait()
        self.queue.put_nowait({'type': 'ended', 'reason': reason})


@dataclass
class Source:
    capture_session_id: str
    listeners: set = field(default_factory=set)
    last_sequence: int = -1
    last_audio: float = field(default_factory=time.monotonic)
    received_audio: bool = False


class AudioHub:
    def __init__(self, max_listeners=4):
        self.sources: dict[str, Source] = {}
        self.max_listeners = max_listeners

    def start(self, device_id, capture_session_id):
        if device_id in self.sources:
            raise HTTPException(409, '该设备已有音频连接')
        source = Source(capture_session_id)
        self.sources[device_id] = source
        return source

    def listen(self, device_id):
        source = self.sources.get(device_id)
        if source is None or not source.received_audio:
            raise HTTPException(409, '目标当前没有可接收音频')
        if len(source.listeners) >= self.max_listeners:
            raise HTTPException(429, '此音源已达到四端并发上限')
        listener = Listener()
        source.listeners.add(listener)
        return source, listener

    def publish(self, source, packet):
        if len(packet) != PACKET_BYTES:
            raise HTTPException(422, '音频帧长度无效')
        magic, sequence, _ = struct.unpack('!4sIQ', packet[:16])
        if magic != b'RG01' or sequence <= source.last_sequence:
            raise HTTPException(422, '音频帧格式或序号无效')
        source.last_sequence = sequence
        source.last_audio = time.monotonic()
        source.received_audio = True
        for listener in tuple(source.listeners):
            if listener.closed:
                source.listeners.discard(listener)
                continue
            try:
                listener.queue.put_nowait(packet)
            except asyncio.QueueFull:
                listener.end('SLOW_LISTENER')
                source.listeners.discard(listener)

    def stop(self, device_id, source, reason):
        if self.sources.get(device_id) is source:
            del self.sources[device_id]
        for listener in tuple(source.listeners):
            listener.end(reason)
        source.listeners.clear()


def install_audio(app, store, clock, epoch, authenticate, bearer, origin_allowed, receive_message):
    hub = AudioHub()
    app.state.audio_hub = hub

    def transport(socket):
        if store.settings.personal_https and socket.url.scheme != 'wss':
            raise HTTPException(403, '私网音频只接受 WSS')

    def owned(session, device_id):
        with store.tx() as db:
            return store.owned_device(db, device_id, session.account_id)

    @app.websocket('/v1/audio/source')
    async def source_channel(socket: WebSocket):
        source = None
        device_id = None
        reason = 'SOURCE_DISCONNECTED'
        try:
            transport(socket)
            token = bearer(socket)
            device_id = store.device_identity(token)
            await socket.accept()
            hello = await receive_message(socket)
            if hello.get('type') != 'source' or hello.get('format') != 'pcm_s16le_16000_mono':
                raise HTTPException(422, '需要有效的端上音频格式')
            report = DeviceReport.model_validate(hello.get('report'))
            if (report.capture != 'CAPTURING' or report.microphone != 'GRANTED'
                    or report.frame_age_ms is None or report.frame_age_ms > 5000
                    or report.capture_session_id is None):
                raise HTTPException(409, '源端必须先由本人启动并收到实际音频帧')
            source = hub.start(device_id, str(report.capture_session_id))
            generation = store.start_channel(device_id, report, clock(), epoch)
            await socket.send_json({'type': 'ready', 'device_id': device_id,
                                    'format': hello['format'], 'max_listeners': hub.max_listeners})
            checked = 0.0
            delivered = set()
            while True:
                if time.monotonic() - checked >= 1:
                    store.device_identity(token)
                    store.sweep(clock(), epoch)
                    pending = store.pending(device_id, generation)
                    delivered.intersection_update(item['command_id'] for item in pending)
                    for command in pending:
                        if command['command_id'] not in delivered:
                            await socket.send_json({'type': 'command', **command})
                            delivered.add(command['command_id'])
                    checked = time.monotonic()
                if time.monotonic() - source.last_audio > 5:
                    reason = 'SOURCE_AUDIO_STALE'
                    raise HTTPException(409, '连续五秒未收到源端音频')
                try:
                    message = await asyncio.wait_for(socket.receive(), timeout=1)
                except asyncio.TimeoutError:
                    continue
                if message['type'] == 'websocket.disconnect':
                    break
                packet = message.get('bytes')
                if packet is not None:
                    first = not source.received_audio
                    hub.publish(source, packet)
                    if first:
                        await socket.send_json({'type': 'audio_started'})
                    continue
                text = message.get('text', '')
                if len(text.encode()) > 32768:
                    raise HTTPException(413, '消息超过限制')
                import json
                payload = json.loads(text)
                if not isinstance(payload, dict):
                    raise HTTPException(422, '消息必须为对象')
                if payload.get('type') in ['report', 'stopped']:
                    updated = DeviceReport.model_validate(payload.get('report'))
                    if str(updated.capture_session_id) != source.capture_session_id:
                        raise HTTPException(409, '采集会话已变更')
                    store.report(device_id, updated, clock(), epoch, generation)
                    if updated.capture != 'CAPTURING':
                        reason = 'SOURCE_STOPPED'
                        break
                elif payload.get('type') == 'ack':
                    body = CommandAck.model_validate(payload)
                    result = store.acknowledge(device_id, body, clock(), epoch, generation)
                    await socket.send_json({'type': 'ack_accepted', **result})
                else:
                    raise HTTPException(422, '未知音频源消息')
        except (HTTPException, ValidationError, ValueError, asyncio.TimeoutError):
            with suppress(RuntimeError, WebSocketDisconnect):
                await socket.send_json({'type': 'ended', 'reason': reason})
        except WebSocketDisconnect:
            pass
        finally:
            if source is not None:
                hub.stop(device_id, source, reason)
            with suppress(RuntimeError, WebSocketDisconnect):
                await socket.close(code=1000)

    @app.websocket('/v1/audio/listen/{device_id}')
    async def listen_channel(socket: WebSocket, device_id: UUID):
        source = listener = None
        key = str(device_id)
        try:
            transport(socket)
            session = authenticate(socket)
            if session.kind == 'browser':
                origin_allowed(socket, required=True)
            owned(session, key)
            await socket.accept()
            hello = await receive_message(socket)
            if hello.get('type') != 'listen':
                raise HTTPException(422, '需要本人主动请求收听')
            if session.kind == 'browser':
                csrf = hello.get('csrf_token')
                if not isinstance(csrf, str) or not hmac.compare_digest(session.csrf_digest, digest(csrf)):
                    raise HTTPException(403, '收听安全确认无效')
            source, listener = hub.listen(key)
            await socket.send_json({'type': 'ready', 'device_id': key,
                                    'capture_session_id': source.capture_session_id,
                                    'format': 'pcm_s16le_16000_mono'})
            while True:
                authenticate(socket)
                owned(session, key)
                if time.monotonic() - source.last_audio > 5:
                    listener.end('SOURCE_AUDIO_STALE')
                try:
                    item = await asyncio.wait_for(listener.queue.get(), timeout=0.5)
                except asyncio.TimeoutError:
                    continue
                if isinstance(item, bytes):
                    authenticate(socket)
                    owned(session, key)
                    await asyncio.wait_for(socket.send_bytes(item), timeout=2)
                else:
                    await socket.send_json(item)
                    break
        except HTTPException as error:
            with suppress(RuntimeError, WebSocketDisconnect):
                await socket.send_json({'type': 'ended', 'reason': error.detail})
        except (WebSocketDisconnect, RuntimeError, ValueError, asyncio.TimeoutError):
            pass
        finally:
            if source is not None and listener is not None:
                source.listeners.discard(listener)
            with suppress(RuntimeError, WebSocketDisconnect):
                await socket.close(code=1000)
