"""通过实际回环端口检查默认服务入口，验证没有测试码通道。"""

import secrets
import socket
import time
from threading import Thread
from uuid import uuid4

import httpx
import psycopg
import uvicorn
from psycopg.conninfo import make_conninfo

from app.database import migrate, schema_files
from app.main import create_app


def test_devices_upgrade_preserves_existing_account_and_session(database):
    # 在本轮临时容器的独立结构中复现仅有首版迁移且已登录的状态。
    with psycopg.connect(database) as db:
        db.execute("CREATE SCHEMA before_devices")
    url = make_conninfo(database, options="-c search_path=before_devices")
    name, digest, sql = next(schema_files())
    account_id = uuid4()
    with psycopg.connect(url) as db:
        db.execute(sql)
        db.execute("""CREATE TABLE roomguard_migrations (LIKE public.roomguard_migrations
                      INCLUDING ALL)""")
        db.execute("INSERT INTO roomguard_migrations(filename, sha256) VALUES (%s, %s)", (name, digest))
        db.execute("""INSERT INTO accounts(id, channel, address, password_hash)
                      VALUES (%s, 'email', 'upgrade@example.org', %s)""", (account_id, secrets.token_hex(32)))
        db.execute("""INSERT INTO auth_sessions(token_hash, account_id, device_id, client, expires_at)
                      VALUES (%s, %s, %s, 'mobile', now()+interval '1 hour')""",
                   (secrets.token_bytes(32), account_id, uuid4()))
    migrate(url)
    migrate(url)
    with psycopg.connect(url) as db:
        assert db.execute("SELECT count(*) FROM devices").fetchone() == (0,)
        assert db.execute("SELECT count(*) FROM device_status").fetchone() == (0,)
        assert db.execute("""SELECT a.id FROM accounts a JOIN auth_sessions s ON a.id=s.account_id
                             WHERE s.revoked_at IS NULL""").fetchall() == [(account_id,)]


def test_http_entrypoint_with_delivery_off(database, monkeypatch, tmp_path):
    monkeypatch.setenv("LOCALAPPDATA", str(tmp_path))
    monkeypatch.setenv("ROOMGUARD_DATABASE_URL", database)
    monkeypatch.setenv("ROOMGUARD_AUTH_SECRET", secrets.token_hex(32))
    monkeypatch.setenv("ROOMGUARD_WEB_ORIGIN", "https://roomguard.test")
    config = uvicorn.Config(create_app(), log_level="warning", access_log=False,
                            proxy_headers=False, ws="none")
    server = uvicorn.Server(config)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        thread = Thread(target=server.run, kwargs={"sockets": [sock]}, daemon=True)
        thread.start()
        try:
            for _ in range(100):
                if server.started:
                    break
                time.sleep(0.05)
            assert server.started
            with httpx.Client(base_url=f"http://127.0.0.1:{port}", trust_env=False) as client:
                assert client.get("/health/ready").json() == {
                    "database": "ready", "delivery": "unconfigured",
                }
                assert client.get("/api/v1/auth/me").status_code == 401
                result = client.post("/api/v1/auth/challenges", json={
                    "channel": "email", "address": "test@example.org", "purpose": "register",
                })
                assert result.status_code == 503
                assert result.json()["code"] == "channel_unavailable"
                paths = client.get("/openapi.json").json()["paths"]
                assert "/api/v1/auth/password/change" in paths
                assert "/api/v1/admin/invitations" in paths
                assert client.get("/api/v1/devices").status_code == 401
                assert "/api/v1/devices/pairings/{pairing_id}/confirm" in paths
                assert "/api/v1/devices/{device_id}/status" in paths
        finally:
            server.should_exit = True
            thread.join(timeout=5)
            assert not thread.is_alive()
