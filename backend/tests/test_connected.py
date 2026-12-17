"""隔离回环 HTTPS，真实 React 页面、移动 Dart 客户端与 PostgreSQL。"""
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from uuid import uuid4

import psycopg
import pytest
import uvicorn

from app.auth.security import Settings
from app.controller import create_controller
from conftest import Mailbox

ROOT = Path(__file__).resolve().parents[2]


def loopback_identity(chain):
    # 每轮使用临时自签名回环证书。只把本轮公钥摘要给隔离浏览器，不修改机器信任库。
    def openssl(*args, data=None):
        return subprocess.run(["openssl", *args], input=data, capture_output=True,
                              timeout=15, check=True).stdout

    pair = openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                   "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
                   "-keyout", "-", "-out", "-")
    cert = pair[pair.index(b"-----BEGIN CERTIFICATE-----"):]
    pub = openssl("x509", "-pubkey", "-noout", data=cert)
    digest = hashlib.sha256(openssl("pkey", "-pubin", "-outform", "DER", data=pub)).digest()
    chain.write(pair)
    chain.flush()
    return cert.decode(), base64.b64encode(digest).decode()


def send(proc, data):
    proc.stdin.write(json.dumps(data, ensure_ascii=True) + "\n")
    proc.stdin.flush()


def drive(url, cert, pin, out, inbox, database):
    email = "flow-" + uuid4().hex[:8] + "@example.org"
    phone = "+12025550169"
    first, second, third = (secrets.token_urlsafe(22) for _ in range(3))
    pipe = dict(stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
    with (subprocess.Popen(["dart", str(ROOT / "mobile/tool/check_client.dart")], **pipe) as mobile,
          subprocess.Popen(["node", str(Path(__file__).with_name("flow.cjs"))], **pipe) as browser):
        def call(action, expected="ok", **extra):
            send(mobile, {"action": action, **extra})
            actual = mobile.stdout.readline().strip()
            if actual != expected:
                raise AssertionError(f"移动 {action} 期望 {expected} 实得 {actual}")

        call("init", cert=cert, url=url, address=email, installation=str(uuid4()))
        send(browser, {"email": email, "phone": phone, "password": first, "next": second, "changed": third,
                       "url": url, "pin": pin, "out": str(out)})
        try:
            while True:
                step = browser.stdout.readline().strip()
                value = None
                if step == "mail":
                    channel, address, purpose, value = inbox.sent.pop()
                    assert address in (email, phone)
                    print("浏览器从隔离收信盒取码", channel, purpose)
                elif step == "pair":
                    call("login", password=first)
                    call("pair")
                    print("Web 邮箱注册与密码登录，移动密码登录，配对申请尚不可见")
                elif step == "confirm":
                    call("confirm")
                    call("confirm", "pairing_unavailable")
                    print("移动确认并拒绝重复核销")
                elif step == "report":
                    call("report")
                    print("Web 查到同一设备，移动提交合成停止报告")
                elif step in ("controller", "monitor"):
                    call("switch", role=step)
                    print("原机切换角色", step)
                elif step == "change":
                    call("me", "session_expired")
                    call("send")
                    call("otp", code=inbox.sent.pop()[3])
                    call("verify")
                    call("change", password=second, new=third)
                    print("Web 改密撤销手机，移动验证码重登及改密")
                elif step == "unbound":
                    call("verify", "device_not_found")
                    print("Web 旧会话失效，验证码重登，解绑后原机凭据被拒")
                elif step == "revoked":
                    call("me", "session_expired")
                    call("login", password=third)
                    print("退出全部会话已撤销移动端")
                elif step == "reset":
                    call("me", "session_expired")
                    call("login", password=second)
                    print("找回专用码重置，旧手机会话失效，新密码登录")
                elif step == "admin":
                    # 仅提升本轮隔离库内专用合成账号，无引导后门。
                    with psycopg.connect(database) as db:
                        assert db.execute("UPDATE accounts SET is_admin=true WHERE address=%s",
                                          (phone,)).rowcount == 1
                    print("手机号注册、密码登录与退出，隔离库配置测试管理员")
                elif step == "disabled":
                    call("me", "session_expired")
                    call("login", "login_failed", password=second)
                    print("管理员停用普通账号，旧会话与新登录均被拒")
                elif step.startswith("finished "):
                    print("启用、创建与撤销邀请码、退出、浏览器存储检查通过，Chrome", step.split()[1])
                    assert browser.wait(timeout=12) == 0
                    break
                else:
                    raise AssertionError("界面检查中断 " + step[:80])
                send(browser, {"ok": True, "value": value})
        finally:
            if browser.poll() is None:
                browser.stdin.close()
            if mobile.poll() is None:
                send(mobile, {"action": "end"})


@pytest.mark.skipif(not os.environ.get("ROOMGUARD_FLOW_OUT"), reason="需专用客户端与回环 TLS 环境")
def test_connected(database):
    base = ROOT / ("DocuN/evidence/S013" if os.environ.get("ROOMGUARD_MEDIA_REGRESSION") == "1"
                   else "DocuN/evidence/S008")
    out = base / os.environ["ROOMGUARD_FLOW_OUT"]
    assert out.resolve().parent == base.resolve()
    out.mkdir(parents=True, exist_ok=False)
    inbox = Mailbox()
    with (socket.socket() as sock,
          tempfile.NamedTemporaryFile(suffix=".pem", delete_on_close=False) as chain):
        cert, pin = loopback_identity(chain)
        sock.bind(("127.0.0.1", 0))
        url = f"https://127.0.0.1:{sock.getsockname()[1]}"
        app = create_controller(Settings(database, secrets.token_bytes(32), url), sender=inbox)
        server = uvicorn.Server(uvicorn.Config(app, access_log=False, proxy_headers=False,
                                ssl_certfile=chain.name, ssl_keyfile=chain.name,
                                log_level="warning", ws="websockets-sansio", ws_max_size=4096,
                                ws_per_message_deflate=False, loop="asyncio:SelectorEventLoop",
                                timeout_graceful_shutdown=4))
        thread = threading.Thread(target=server.run, kwargs={"sockets": [sock]})
        thread.start()
        try:
            for _ in range(150):
                if server.started:
                    break
                time.sleep(.1)
            assert server.started
            if os.environ.get("ROOMGUARD_WIDGET_ONLY") != "1":
                drive(url, cert, pin, out, inbox, database)
            if os.environ.get("ROOMGUARD_WIDGET") == "1":
                widget(url, cert, database, inbox)
            assert not inbox.sent
        finally:
            server.should_exit = True
            thread.join(timeout=12)
            assert not thread.is_alive()


def widget(url, cert, database, inbox):
    # 在测试库内创建一次性普通用户。原生通道由 Flutter 测试替身接收，网络使用实际服务。
    from app.auth.security import HASHER

    account, installation = uuid4(), uuid4()
    email, password = f"widget-{account.hex[:8]}@example.org", secrets.token_urlsafe(24)
    with psycopg.connect(database) as db:
        db.execute("INSERT INTO accounts(id,channel,address,password_hash) VALUES (%s,'email',%s,%s)",
                   (account, email, HASHER.hash(password)))
    env = {**os.environ, "RG_WIDGET_ORIGIN": url, "RG_WIDGET_CERT": cert,
           "RG_WIDGET_DEVICE": str(installation), "RG_WIDGET_EMAIL": email, "RG_WIDGET_PASSWORD": password}
    flutter = Path(env["FLUTTER_ROOT"]) / "bin/flutter.bat"
    proc = subprocess.run([str(flutter), "--no-version-check", "test", "--no-pub", "--reporter",
                           "expanded", "test/live_flow_test.dart"], env=env, cwd=ROOT / "mobile",
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=150)
    output = proc.stdout.decode("utf-8", errors="replace").replace(password, "[已排除]").replace(email, "[测试邮箱]")
    print(output[:3000])
    if proc.returncode != 0:
        pytest.fail(f"Flutter 联调退出码 {proc.returncode}，详见前面的脱敏输出")
    assert inbox.sent.pop()[:3] == ("email", email, "login")
    print("Flutter 登录码请求、邮箱提示、重发倒计时和切换回密码登录已核对。")
    with psycopg.connect(database) as db:
        row = db.execute("""SELECT role, role_version, revoked_at IS NOT NULL, device_key_hash IS NULL
                            FROM devices WHERE account_id=%s AND installation_id=%s""",
                         (account, installation)).fetchone()
        assert row == ("monitor", 2, True, True)
        assert db.execute("SELECT count(*) FROM auth_sessions WHERE account_id=%s AND revoked_at IS NULL",
                          (account,)).fetchone() == (0,)
    print("Flutter 真实接口与数据库核账通过。角色版本 2，已解绑，旧凭据已清，活动会话 0。")
