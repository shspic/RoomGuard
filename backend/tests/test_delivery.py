"""在回环 TLS 接收短信 RPC 和 SMTP，使用隔离凭据与合成账号。"""

import asyncio
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import smtplib
import ssl
from contextlib import contextmanager
from email import policy
from email.parser import BytesParser
from http.client import HTTPSConnection
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import StreamRequestHandler, TCPServer
from threading import Thread
from urllib.parse import parse_qs, urlsplit
from uuid import UUID

import httpx
import pytest

from app.auth import delivery
from app.configure_delivery import load_delivery, location, main, save
from app.controller import create_controller
from conftest import ORIGIN
from identity_helpers import AUTH, bearer, email, mobile, secret
from test_connected import loopback_identity

pytestmark = pytest.mark.skipif(os.name != "nt", reason="配置使用 Windows 用户 DPAPI")


class Sms(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        url = urlsplit(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query, strict_parsing=True).items()}
        headers = {k.lower(): v for k, v in self.headers.items()}
        keys = sorted(k for k in headers if k.startswith("x-acs-") or k == "host")
        named = ";".join(keys)
        lines = "".join(k + ":" + headers[k] + "\n" for k in keys)
        empty = hashlib.sha256(b"").hexdigest()
        canonical = f"POST\n/\n{url.query}\n{lines}\n{named}\n{empty}"
        digest = hashlib.sha256(canonical.encode()).hexdigest()
        key_id, key = self.server.pair
        signed = hmac.new(key.encode(), ("ACS3-HMAC-SHA256\n" + digest).encode(), "sha256").hexdigest()
        auth = f"ACS3-HMAC-SHA256 Credential={key_id},SignedHeaders={named},Signature={signed}"
        valid = (hmac.compare_digest(headers["authorization"], auth)
                 and headers["host"] == "dypnsapi.aliyuncs.com"
                 and headers["x-acs-action"] == "SendSmsVerifyCode"
                 and headers["x-acs-version"] == "2017-05-25"
                 and headers["x-acs-content-sha256"] == empty and url.path == "/")
        code = "0" + f"{secrets.randbelow(100_000):05d}"
        self.server.records.append((valid, query, code))
        if self.server.mode == "drop":
            return
        self.send_response(200)
        self.end_headers()
        ok = self.server.mode != "deny" and valid
        model = {"OutId": query["OutId"], "VerifyCode": code}
        if self.server.mode == "mismatch":
            model["OutId"] = "wrong"
        if self.server.mode == "incomplete":
            model.pop("VerifyCode")
        self.wfile.write(json.dumps({"Success": ok, "Code": "OK" if ok else "INVALID_PARAMETERS",
                                     "Model": model}).encode())


class Mail(StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(6)
        self.wfile.write(b"220 test\r\n")
        authenticated = False
        envelope = []
        while line := self.rfile.readline():
            cmd = line.split()[0].upper()
            if cmd == b"EHLO":
                self.wfile.write(b"250-local\r\n250 AUTH PLAIN\r\n")
            elif cmd == b"AUTH":
                expected = "\0" + "\0".join(self.server.pair)
                authenticated = hmac.compare_digest(base64.b64decode(line.split()[-1]), expected.encode())
                self.wfile.write(b"235 Accepted\r\n" if authenticated else b"535 Rejected\r\n")
            elif cmd in (b"MAIL", b"RCPT"):
                envelope.append(line.decode().strip().lower())
                self.wfile.write(b"250 OK\r\n")
            elif cmd == b"DATA":
                self.wfile.write(b"354 Continue\r\n")
                parts = []
                while chunk := self.rfile.readline():
                    if chunk == b".\r\n":
                        break
                    parts.append(chunk)
                data = b"".join(parts)
                self.server.records.append((authenticated, envelope, BytesParser(policy=policy.default).parsebytes(data)))
                if self.server.mode == "drop":
                    return
                self.wfile.write(b"250 OK\r\n" if self.server.mode == "ok" else b"550 Rejected\r\n")
                return
            else:
                return


@contextmanager
def endpoint(server, handler, pair, context):
    with server(("127.0.0.1", 0), handler) as local:
        local.socket = context.wrap_socket(local.socket, server_side=True)
        local.records, local.mode, local.pair = [], "ok", pair
        thread = Thread(target=local.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield local
        finally:
            local.shutdown()
            thread.join(timeout=3)


@pytest.fixture
def config(monkeypatch, tmp_path):
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path))
    monkeypatch.setenv("ROOMGUARD_AUTH_SECRET", secrets.token_hex(32))
    monkeypatch.setenv("ROOMGUARD_WEB_ORIGIN", ORIGIN)
    return {"phone": (secrets.token_hex(12), secret()), "email": (email()["address"], secrets.token_hex(8))}


def test_same_folder_rename_not_supported(config, monkeypatch):
    from app import configure_delivery

    def rejected(*_):
        raise OSError(0, "同目录改名失败", None, 17)

    monkeypatch.setattr(Path, "replace", rejected)
    save(ORIGIN, "phone", config["phone"])
    path = location(ORIGIN, "phone")[0]
    first = path.read_bytes()
    save(ORIGIN, "phone", (secrets.token_hex(12), secret()))
    previous = path.read_bytes()
    assert previous != first and load_delivery(ORIGIN).status["phone"] == "configured"
    assert not list(path.parent.glob("*.tmp"))
    original = configure_delivery._write_checked

    def fail_once(stream, blob):
        if Path(stream.name) == path and blob != previous:
            stream.write(b"partial")
            raise OSError("写入失败")
        original(stream, blob)

    with monkeypatch.context() as patch:
        patch.setattr(configure_delivery, "_write_checked", fail_once)
        with pytest.raises(OSError):
            save(ORIGIN, "phone", config["phone"])
    assert path.read_bytes() == previous
    save(ORIGIN, "phone", None)
    assert load_delivery(ORIGIN).status["phone"] == "unconfigured"


def test_hidden_setup_status_disable_and_isolation(config, monkeypatch, capsys):
    monkeypatch.setattr("sys.stdin.isatty", lambda: True)
    monkeypatch.setattr("sys.stderr.isatty", lambda: True)
    monkeypatch.setattr("builtins.input", lambda _: "YES")
    for channel, pair in config.items():
        inputs = iter(pair)
        monkeypatch.setattr("getpass.getpass", lambda _: next(inputs))
        monkeypatch.setattr("sys.argv", ["configure_delivery", channel])
        main()
        raw = location(ORIGIN, channel)[0].read_bytes()
        assert all(item.encode() not in raw for item in pair)
    monkeypatch.setattr("sys.argv", ["configure_delivery", "status"])
    main()
    message = capsys.readouterr().out
    assert message.count(" configured") == 2
    assert all(item not in message for pair in config.values() for item in pair)
    assert set(load_delivery("https://other.test").status.values()) == {"unconfigured"}
    phone = location(ORIGIN, "phone")[0]
    phone.write_bytes(location(ORIGIN, "email")[0].read_bytes())
    assert load_delivery(ORIGIN).status == {"phone": "unavailable", "email": "configured"}
    monkeypatch.setattr("sys.argv", ["configure_delivery", "email", "--disable"])
    main()
    assert load_delivery(ORIGIN).status["email"] == "unconfigured"


@pytest.fixture
async def live(config, database, monkeypatch, tmp_path):
    monkeypatch.setenv("ROOMGUARD_DATABASE_URL", database)
    for channel, pair in config.items():
        save(ORIGIN, channel, pair)
    with (tmp_path / "loop.pem").open("wb") as output:
        cert, _ = loopback_identity(output)
    server = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server.load_cert_chain(tmp_path / "loop.pem")
    trust = ssl.create_default_context(cadata=cert)
    mail_client = smtplib.SMTP_SSL
    with (endpoint(HTTPServer, Sms, config["phone"], server) as sms,
          endpoint(TCPServer, Mail, config["email"], server) as mail):
        def local_sms(host, *, timeout, context):
            assert host == "dypnsapi.aliyuncs.com" and context.check_hostname
            return HTTPSConnection(*sms.server_address, timeout=timeout, context=trust)

        def local_mail(host, port, *, local_hostname, timeout, context):
            assert (host, port) == ("smtp.gmail.com", 465) and context.check_hostname
            assert local_hostname == "[127.0.0.1]"
            return mail_client(*mail.server_address, local_hostname=local_hostname, timeout=timeout, context=trust)

        monkeypatch.setattr(delivery, "HTTPSConnection", local_sms)
        monkeypatch.setattr(smtplib, "SMTP_SSL", local_mail)
        app = create_controller()
        async with app.router.lifespan_context(app), httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url=ORIGIN,
        ) as client:
            yield client, {"email": mail, "phone": sms}, app.state.pool


@pytest.mark.anyio
@pytest.mark.parametrize("channel", ["phone", "email"])
async def test_register_login_and_reset(live, channel):
    client, servers, pool = live
    records = servers[channel].records
    target = email() if channel == "email" else {"channel": channel, "address": "13900001234"}
    status = (await client.get("/health/ready")).json()
    assert status == {"database": "ready", "delivery": "configured",
                      "channels": {"email": "configured", "phone": "configured"}}
    assert not records

    async def get_code(purpose):
        old = len(records)
        request = {**target, "purpose": purpose}
        replies = await asyncio.gather(*(client.post(AUTH + "/challenges", json=request) for _ in range(2)))
        assert sorted(r.status_code for r in replies) == [202, 429]
        assert len(records) == old + 1
        body = next(r for r in replies if r.status_code == 202).json()
        assert set(body) == {"challenge_id", "expires_at"}
        ref = UUID(body["challenge_id"]).hex
        if channel == "phone":
            valid, query, code = records.pop()
            assert valid and query["PhoneNumber"] == target["address"] and query["CountryCode"] == "86"
            assert query["SignName"] == "恒创联众" and query["OutId"] == ref
            assert query["TemplateCode"] == ("100003" if purpose == "reset" else "100001")
            assert query["ReturnVerifyCode"] == "true" and query["AutoRetry"] == "0"
            assert query["CodeType"] == "1" and query["CodeLength"] == "6"
            params = json.loads(query["TemplateParam"])
            assert params == {"min": "5", "code": "##code##"}
        else:
            valid, envelope, msg = records.pop()
            assert valid and len(envelope) == 2 and envelope[1] == f"rcpt to:<{target['address']}>"
            assert msg["To"] == target["address"] and ref in msg["Message-ID"]
            label = {"login": "登录验证码", "register": "注册验证码", "reset": "找回密码专用验证码"}[purpose]
            assert msg["Subject"] == f"RoomGuard · {label}" and label in msg.get_content()
            code, = re.findall(r"\b[0-9]{6}\b", msg.get_content())
        assert re.fullmatch("[0-9]{6}", code)
        with pool.connection() as db:
            row = db.execute("SELECT code_hash, delivered FROM verification_challenges WHERE id=%s",
                             (body["challenge_id"],)).fetchone()
            assert row["delivered"] and len(row["code_hash"]) == 32
        return {**target, "challenge_id": body["challenge_id"], "code": code}

    registration = await get_code("register")
    password = secret()
    result = await client.post(AUTH + "/register", json={**registration, "password": password})
    assert result.status_code == 201
    login = mobile(await get_code("login"))
    headers = bearer(await client.post(AUTH + "/login", json=login))
    assert (await client.post(AUTH + "/login", json=login)).status_code == 401
    reset = await get_code("reset")
    assert (await client.post(AUTH + "/login", json=mobile(reset))).status_code == 401
    result = await client.post(AUTH + "/password/reset", json={**reset, "new_password": secret()})
    assert result.status_code == 204
    assert (await client.get(AUTH + "/me", headers=headers)).status_code == 401
    assert not any(server.records for server in servers.values())


@pytest.mark.anyio
async def test_refusal_ambiguity_and_ineligible(live, caplog):
    client, servers, pool = live
    for channel, server in servers.items():
        for mode in ("deny", "drop"):
            server.mode = mode
            target = email() if channel == "email" else {
                "channel": "phone", "address": "13900001235" if mode == "deny" else "13900001236"}
            req = {**target, "purpose": "register"}
            result = await client.post(AUTH + "/challenges", json=req)
            assert result.status_code == 503
            assert result.json()["code"] == ("delivery_pending" if mode == "drop" else "channel_unavailable")
            assert (await client.post(AUTH + "/challenges", json=req)).status_code == 429
            assert len(server.records) == 1
            record = server.records.pop()
            if channel == "phone":
                query = record[1]
                ref = query["OutId"]
                code = record[2]
            else:
                ref = record[2]["Message-ID"][1:].split("@")[0]
                code, = re.findall(r"\b[0-9]{6}\b", record[2].get_content())
            assert target["address"] not in caplog.text + result.text
            assert all(v not in caplog.text + result.text for v in server.pair)
            if mode == "drop":
                assert ref in caplog.text and result.json()["request_id"] in caplog.text
            with pool.connection() as db:
                assert not db.execute("SELECT delivered FROM verification_challenges WHERE id=%s",
                                      (UUID(ref),)).fetchone()["delivered"]
            attempt = {**target, "challenge_id": ref, "code": code, "password": secret()}
            assert (await client.post(AUTH + "/register", json=attempt)).status_code == 401
            result = await client.post(AUTH + "/challenges", json={**target, "purpose": "login"})
            assert result.status_code == 202 and not server.records
    response = await client.post(AUTH + "/challenges", json={
        "channel": "phone", "address": "+12025550101", "purpose": "register"})
    assert response.status_code == 422 and not servers["phone"].records


@pytest.mark.anyio
async def test_unconfirmed_sms_and_one_channel_only(live):
    client, servers, pool = live
    save(ORIGIN, "email", None)
    for i, mode in enumerate(("incomplete", "mismatch")):
        servers["phone"].mode = mode
        address = f"1390000124{i}"
        result = await client.post(AUTH + "/challenges", json={
            "channel": "phone", "address": address, "purpose": "register"})
        assert result.status_code == 503 and result.json()["code"] == "delivery_pending"
        _, query, _ = servers["phone"].records.pop()
        with pool.connection() as db:
            row = db.execute("SELECT delivered FROM verification_challenges WHERE id=%s",
                             (UUID(query["OutId"]),)).fetchone()
            assert row["delivered"] is False
    app = create_controller()
    async with app.router.lifespan_context(app), httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url=ORIGIN,
    ) as partial:
        assert (await partial.get("/health/ready")).json() == {
            "database": "ready", "delivery": "partial",
            "channels": {"email": "unconfigured", "phone": "configured"},
        }
        for purpose in ("register", "login"):
            res = await partial.post(AUTH + "/challenges", json={**email(), "purpose": purpose})
            assert res.status_code == 503 and res.json()["code"] == "channel_unavailable"
        assert not servers["email"].records
