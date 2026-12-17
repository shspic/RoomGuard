"""使用真实 HTTPS/WSS 和当轮数据库。音频只有合成 PCM。"""
import json
import secrets
import socket
import ssl
import struct
import tempfile
import threading
import time
from contextlib import ExitStack
from types import SimpleNamespace
from uuid import uuid4

import httpx
import pytest
import uvicorn
from websockets.exceptions import ConnectionClosed, InvalidStatus
from websockets.sync.client import connect

from app.auth.security import COOKIE, Settings
from app.controller import create_controller
from app.media import Closed, Grant, Hub, Source, Viewer, parse_frame, upstream
from conftest import Mailbox
from test_connected import loopback_identity


@pytest.fixture
def media_lab(database):
    with (socket.socket() as sock, tempfile.NamedTemporaryFile(suffix=".pem", delete_on_close=False) as chain,
          ExitStack() as opened):
        pem, pin = loopback_identity(chain)
        trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        trust.load_verify_locations(cadata=pem)
        sock.bind(("127.0.0.1", 0))
        origin = f"https://127.0.0.1:{sock.getsockname()[1]}"
        inbox = Mailbox()
        app = create_controller(Settings(database, secrets.token_bytes(32), origin), sender=inbox)
        server = uvicorn.Server(uvicorn.Config(app, access_log=False, proxy_headers=False, log_level="warning",
            loop="asyncio:SelectorEventLoop",
            ws="websockets-sansio", ws_max_size=4096, ws_per_message_deflate=False, timeout_graceful_shutdown=4,
            ssl_certfile=chain.name, ssl_keyfile=chain.name))
        thread = threading.Thread(target=server.run, kwargs={"sockets": [sock]}, daemon=True)
        thread.start()
        try:
            for _ in range(150):
                if server.started:
                    break
                time.sleep(.05)
            assert server.started

            def http():
                return opened.enter_context(httpx.Client(base_url=origin, verify=trust, trust_env=False,
                                                        headers={"Origin": origin}))

            def register():
                target = {"channel": "email", "address": f"lab-{uuid4().hex[:10]}@example.org"}
                auth = http()
                one = auth.post("/api/v1/auth/challenges", json={**target, "purpose": "register"})
                credentials = {**target, "password": secrets.token_urlsafe(24)}
                assert auth.post("/api/v1/auth/register", json={
                    **credentials, "challenge_id": one.json()["challenge_id"], "code": inbox.sent.pop()[3],
                }).status_code == 201
                return credentials

            def login(who, kind="web"):
                client = http()
                response = client.post("/api/v1/auth/login", json={**who, "client": kind, "device_id": str(uuid4())})
                assert response.status_code == 200
                if kind == "mobile":
                    client.headers["Authorization"] = "Bearer " + response.json()["access_token"]
                return client

            def start(client, ticket, expected=True, web=True, other_origin=None):
                headers = ({"Cookie": COOKIE+"="+client.cookies[COOKIE]} if web else
                           {"Authorization": client.headers["Authorization"]})
                ws = opened.enter_context(connect("wss"+origin[5:]+"/ws/v1/media", ssl=trust, proxy=None,
                    origin=other_origin or (origin if web else None), additional_headers=headers, close_timeout=1))
                ws.send(ticket)
                if expected:
                    assert json.loads(ws.recv(timeout=3))["type"] == "ready"
                return ws

            def phone(who, name="测试房间"):
                c = login(who, "mobile")
                pair = "/api/v1/devices/pairings"
                offer = c.post(pair, json={"name": name, "role": "monitor", "platform": "android"}).json()
                device = c.post(pair + "/" + offer["pairing_id"] + "/confirm",
                                json={"proof": offer["proof"], "confirm": True}).json()
                base = "/api/v1/devices/" + device["device_id"]
                proof = {"device_key": device["device_key"], "role_version": 0}
                return c, base, proof

            def publish(c, base, proof):
                grant = c.post(base+"/publishers", json=proof)
                assert grant.status_code == 200
                pub = start(c, grant.json()["ticket"], web=False)
                assert json.loads(pub.recv(timeout=3)) == {"type": "demand", "count": 0}
                return pub

            yield SimpleNamespace(**{k: v for k, v in locals().items() if k in (
                "register", "login", "phone", "start", "publish", "origin", "pin", "pem", "app", "trust")})
        finally:
            opened.close()
            server.should_exit = True
            thread.join(timeout=12)
            assert not thread.is_alive()


def packet(n, offset, data=bytes(3200)):
    return struct.pack(">4sIQQ", b"RG01", n, int(time.time()*1000), offset) + data


def closed(ws, code):
    with pytest.raises(ConnectionClosed) as exc:
        for _ in range(8):
            ws.recv(timeout=3)
    assert exc.value.rcvd.code in (code if isinstance(code, tuple) else (code,))


def test_four_isolated_listeners_and_source_revocation(media_lab):
    lab = media_lab
    who = lab.register()
    phone, base, proof = lab.phone(who)
    path = base + "/listeners"
    viewers = [lab.login(who) for _ in range(5)]
    assert viewers[0].post(path, json={}).json()["code"] == "no_stream"
    assert lab.login(lab.register()).post(path, json={}).status_code == 404
    assert phone.post(path, json={}).status_code == 403
    assert phone.post(base+"/publishers", json={**proof, "device_key": "z"*43}).status_code == 404
    publisher = lab.publish(phone, base, proof)

    def ticket(i):
        return viewers[i].post(path, json={}).json()["ticket"]

    one = ticket(0)
    with pytest.raises(InvalidStatus):
        lab.start(viewers[0], one, other_origin="https://invalid.example")
    closed(lab.start(viewers[1], one, False), 4401)
    tickets = [ticket(i) for i in range(5)]
    sockets = []
    for i in range(4):
        began = time.monotonic()
        sockets.append(lab.start(viewers[i], tickets[i]))
        print(f"第 {i+1} 个收听端握手与核验 {time.monotonic()-began:.3f} 秒")
    closed(lab.start(viewers[0], tickets[0], False), 4401)
    closed(lab.start(viewers[4], tickets[4], False), 4429)
    assert viewers[4].post(path, json={}).json()["code"] == "listener_limit"
    data = packet(1, 0)
    publisher.send(data)
    for stream in sockets:
        assert stream.recv(timeout=3) == data
    for _ in range(6):
        reply = json.loads(publisher.recv(timeout=3))
        if reply["type"] == "ack":
            assert reply["seq"] == 1
            break
    else:
        pytest.fail("发布端未收到接受回执")
    print("四端收到同一有效静音帧，第五端在申请与握手均被拒，跨来源、错会话和旧票拒绝")
    sockets[0].close()
    for _ in range(30):
        if len(lab.app.state.hub.controllers) == 3:
            break
        time.sleep(.05)
    new = lab.start(viewers[4], ticket(4))
    data = packet(2, 1600)
    publisher.send(data)
    for stream in [new, *sockets[1:]]:
        assert stream.recv(timeout=3) == data
    assert viewers[0].post(base+"/unbind", json={"confirm": True}).status_code == 401
    assert viewers[0].post(base+"/unbind", json={"confirm": True, "current_password": who["password"]}).status_code == 204
    for stream in [new, *sockets[1:]]:
        closed(stream, (4401, 4409))
    closed(publisher, 4401)
    print("结束一端后释放名额，解绑后已有收听端和发布端断开")


def test_change_source_role_and_password(media_lab):
    lab = media_lab
    who = lab.register()
    web = lab.login(who)
    a, first, proof = lab.phone(who, "甲")
    b, second, other = lab.phone(who, "乙")
    pa, pb = lab.publish(a, first, proof), lab.publish(b, second, other)

    def listen(path):
        return lab.start(web, web.post(path+"/listeners", json={}).json()["ticket"])

    listener = listen(first)
    active = listen(second)
    closed(listener, 4409)
    pa.send(packet(1, 0))
    sample = packet(1, 0, bytes([2, 0])*1600)
    pb.send(sample)
    assert active.recv(timeout=3) == sample
    assert a.post(first+"/role", json={**proof, "role": "controller", "confirm": True}).status_code == 200
    closed(pa, 4401)
    assert web.post("/api/v1/auth/password/change", json={
        "current_password": who["password"], "new_password": secrets.token_urlsafe(22),
    }).status_code == 200
    closed(pb, 4401)
    closed(active, (4401, 4409))
    print("换源只留新来源，角色变更和改密撤销在播连接")


def test_reject_stale_audio_and_expired_offer():
    for bad in (b"", packet(1, 5), packet(3, 0), packet(3, 9, b"x"), packet(4, 9, bytes(3202)),
                b"RG02"+packet(3, 9)[4:], struct.pack(">4sIQQ", b"RG01", 3, 0, 9)+b"aa"):
        with pytest.raises(Closed):
            parse_frame(bad, 2, 8)
    hub = Hub()
    a = Grant(uuid4(), uuid4(), 0, uuid4(), secrets.token_bytes(32), False, uuid4(), expires=0)
    hub.issue(a)
    hub.issue(Grant(uuid4(), uuid4(), 0, uuid4(), secrets.token_bytes(32), False, uuid4()))
    assert len(hub.offers) == 1


def test_logout_during_silence_and_late_frames(media_lab):
    lab = media_lab
    who = lab.register()
    phone, base, proof = lab.phone(who)
    web = lab.login(who)
    publisher = lab.publish(phone, base, proof)
    viewer = lab.start(web, web.post(base+"/listeners", json={}).json()["ticket"])
    assert json.loads(publisher.recv(timeout=3))["count"] == 1
    assert web.post("/api/v1/auth/logout-all", json={"confirm": True}).status_code == 204
    closed(publisher, 4401)
    closed(viewer, (4401, 4409))
    print("无音频时退出全部会话仍关闭发布和收听")
    c, base, proof = lab.phone(who)
    pub = lab.publish(c, base, proof)
    data = packet(1, 0)
    pub.send(data)
    assert json.loads(pub.recv(timeout=3))["seq"] == 1
    pub.send(data)
    closed(pub, 4400)
    print("重复音频序号被拒绝")


def test_browser_only_local_verification(media_lab):
    who = media_lab.register()
    phone = media_lab.login(who, "mobile")
    web = media_lab.login(who)
    owner = web.get("/api/v1/auth/me").json()["account_id"]
    clip = str(uuid4())
    for action, extra in (("policy", {}), ("delete", {"clip_id": clip})):
        path = "/api/v1/auth/verify-local-" + action
        body = {"current_password": who["password"], **extra}
        assert phone.post(path, json=body).status_code == 403
        assert web.post(path, json=body, headers={"X-RoomGuard-Account": str(uuid4())}).status_code == 401
        assert web.post(path, json={**extra, "current_password": "wrong"}).status_code == 401
        assert web.post(path, json=body).json() == {"account_id": owner, **extra}
    events = {e["kind"] for e in web.get("/api/v1/auth/security-events").json()}
    assert {"local_delete_denied", "local_delete_verified", "local_policy_denied", "local_policy_verified"} <= events


@pytest.mark.anyio
async def test_slow_viewer_queue_does_not_block_live_frames(monkeypatch):
    # 确定性地让一个接收队列停读，另一个逐帧读取。授权另由实际 WSS 用例覆盖。
    grant = Grant(uuid4(), uuid4(), 0, uuid4(), secrets.token_bytes(32), True, uuid4())
    slow, fast = Viewer(grant), Viewer(grant)
    source = Source(grant, {slow, fast})
    frames = [packet(i + 1, i * 1600) for i in range(10)]
    packets = iter(frames)
    forwarded = []

    async def authorized(*args):
        return None

    async def receive():
        frame = next(packets, None)
        if frame is None:
            return {"type": "websocket.disconnect"}
        return {"type": "websocket.receive", "bytes": frame}

    async def control(message):
        if message["type"] == "ack":
            forwarded.append(fast.queue.get_nowait())

    monkeypatch.setattr("app.media.require_active", authorized)
    await upstream(SimpleNamespace(receive=receive, send_json=control), source)
    assert forwarded == frames
    assert [slow.queue.get_nowait() for _ in range(slow.queue.qsize())] == frames[-6:]

def test_publisher_reconnect_scoped_to_authorized_transfer(media_lab):
    lab = media_lab
    who = lab.register()
    c, base, proof = lab.phone(who)
    web = lab.login(who)
    payload = {**proof, "publication": secrets.token_urlsafe(16)}

    def publish():
        grant = c.post(base + "/publishers", json=payload).json()
        sender = lab.start(c, grant["ticket"], web=False)
        assert json.loads(sender.recv(timeout=3))["type"] == "demand"
        return grant["stream"], sender

    stream, source = publish()
    client = lab.start(web, web.post(base+"/listeners", json={}).json()["ticket"])
    source.close(4013)
    closed(client, 1013)
    assert web.post(base+"/listeners", json={}).json()["code"] == "no_stream"
    again, source = publish()
    assert again == stream
    client = lab.start(web, web.post(base+"/listeners", json={}).json()["ticket"])
    audio = packet(1, 0)
    source.send(audio)
    assert client.recv(timeout=3) == audio
    source.close(1000)
    closed(client, 4409)
    payload["publication"] = secrets.token_urlsafe(16)
    assert publish()[0] != stream
    print("上行短断恢复原传输身份，主动停止明确终止，重新授权产生新流")
