"""使用项目已有的回环 HTTPS 夹具和 Playwright，合成两段浏览器原档。"""

import base64
import json
import os
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from uuid import uuid4

import httpx
import psycopg
import pytest
import uvicorn

from app.analysis import providers, vault
from app.auth.security import HASHER, Settings
from app.controller import create_controller
from test_analysis_speech import synthetic_pcm
from test_connected import ROOT, loopback_identity


@pytest.mark.skipif(os.name != "nt" or not os.environ.get("ROOMGUARD_ANALYSIS_BROWSER"),
                    reason="需要本地 Whisper、Chrome、Playwright Core 和回环 HTTPS")
def test_analysis_browser(database, tmp_path, monkeypatch):
    base = ROOT / "DocuN/evidence/S016"
    out = base / ("analysis-" + os.environ["ROOMGUARD_ANALYSIS_BROWSER"])
    assert out.resolve().parent == base.resolve()
    out.mkdir(exist_ok=False)
    calls = []

    def model_list(req):
        calls.append((req.method, str(req.url)))
        return httpx.Response(200, json={"data": []})

    monkeypatch.setattr(vault, "key_path", lambda version: tmp_path / (version.hex + ".bin"))
    monkeypatch.setattr(providers, "client", lambda _: httpx.Client(transport=httpx.MockTransport(model_list)))
    account, password = uuid4(), secrets.token_urlsafe(24)
    email = f"flow-{account.hex[:6]}@example.org"
    with psycopg.connect(database) as db:
        db.execute("INSERT INTO accounts(id,channel,address,password_hash) VALUES (%s,'email',%s,%s)",
                   (account, email, HASHER.hash(password)))
    with socket.socket() as sock, tempfile.NamedTemporaryFile(suffix=".pem", delete_on_close=False) as chain:
        _, pin = loopback_identity(chain)
        sock.bind(("127.0.0.1", 0))
        url = f"https://127.0.0.1:{sock.getsockname()[1]}"
        app = create_controller(Settings(database, secrets.token_bytes(32), url))
        server = uvicorn.Server(uvicorn.Config(app, access_log=False, proxy_headers=False,
                                ssl_certfile=chain.name, ssl_keyfile=chain.name, log_level="warning",
                                loop="asyncio:SelectorEventLoop", timeout_graceful_shutdown=4))
        thread = threading.Thread(target=server.run, kwargs={"sockets": [sock]})
        thread.start()
        try:
            for _ in range(150):
                if server.started:
                    break
                time.sleep(.1)
            assert server.started
            payload = {"url": url, "pin": pin, "out": str(out), "email": email, "password": password,
                       "secret": secrets.token_urlsafe(32), "pcm": base64.b64encode(synthetic_pcm()).decode()}
            result = subprocess.run(["node", str(base / "analysis-browser.cjs")],
                                    input=json.dumps(payload), timeout=150, encoding="utf-8")
            assert result.returncode == 0
            assert calls == [("GET", providers.HOSTS["openai"] + "/models")]
            with psycopg.connect(database) as db:
                tasks = db.execute("""SELECT purpose,state,attempts FROM analysis_tasks
                                   WHERE account_id=%s ORDER BY purpose,state""", (account,)).fetchall()
                assert tasks == [("audio", "deleted", 1), ("audio", "done", 1), ("text", "deleted", 1)]
            print("实测摘要和逐段验证删除后的任务状态", tasks, "模拟供应商调用仅 1 次无正文验证")
        finally:
            server.should_exit = True
            thread.join(timeout=12)
            assert not thread.is_alive()
