"""按需启动手机验收用的隔离实例。仅由 pytest 显式调用，不引入正式服务。"""
import asyncio
import getpass
import os
import secrets
import sys
from uuid import uuid4

import httpx
import pytest
import uvicorn

from app.auth.security import Settings
from app.controller import create_controller
from conftest import Mailbox, ORIGIN

ADDRESS = "roomguard-lab@example.org"


async def register(settings, password, email):
    # 服务监听前在进程内走完整注册流程，收信盒不挂到可访问的服务上。
    inbox = Mailbox()
    app = create_controller(settings, sender=inbox)
    target = {"channel": "email", "address": email}
    async with app.router.lifespan_context(app), httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url=settings.origin
    ) as client:
        challenge = await client.post("/api/v1/auth/challenges", json={**target, "purpose": "register"})
        if challenge.status_code != 202 or len(inbox.sent) != 1:
            pytest.fail("隔离收信盒未接收本次注册挑战")
        channel, address, purpose, code = inbox.sent.pop()
        if (channel, address, purpose) != ("email", email, "register"):
            pytest.fail("注册挑战用途不匹配")
        response = await client.post("/api/v1/auth/register", json={
            **target, "password": password, "challenge_id": challenge.json()["challenge_id"], "code": code,
        })
        if response.status_code != 201:
            pytest.fail("未完成本轮隔离注册，请核对测试密码长度")


@pytest.mark.anyio
async def test_lab_login(database):
    settings = Settings(database, secrets.token_bytes(32), ORIGIN)
    password = secrets.token_urlsafe(22)
    email = "lab-check@example.org"
    await register(settings, password, email)
    app = create_controller(settings)
    async with app.router.lifespan_context(app), httpx.AsyncClient(
        transport=httpx.ASGITransport(app=app), base_url=ORIGIN
    ) as client:
        assert (await client.get("/")).status_code == 200
        target = {"channel": "email", "address": email}
        assert (await client.post("/api/v1/auth/challenges", json={**target, "purpose": "login"})).status_code == 503
        result = await client.post("/api/v1/auth/login", json={
            **target, "client": "mobile", "device_id": str(uuid4()), "password": password,
        })
        assert result.status_code == 200
        profile = await client.get("/api/v1/auth/me", headers={
            "Authorization": "Bearer " + result.json()["access_token"],
        })
        assert profile.status_code == 200 and profile.json()["is_admin"] is False


def test_private_phone(database):
    if not sys.stdin.isatty() or not os.environ.get("ROOMGUARD_LAB_ORIGIN"):
        pytest.skip("需在交互终端单独指定已授权且受信任的私网 HTTPS 来源")
    settings = Settings(database, secrets.token_bytes(32), os.environ["ROOMGUARD_LAB_ORIGIN"])
    password = getpass.getpass("仅本轮测试的新密码，15 至 128 个字符，勿用个人密码：")
    if not 15 <= len(password) <= 128:
        pytest.fail("测试密码长度不符合要求")
    asyncio.run(register(settings, password, ADDRESS))
    del password
    print("本轮隔离账号", ADDRESS, "，仅供合成数据。停止实例后账号及配对失效。")
    print("私网 HTTPS 代理目标为 127.0.0.1:8766。先停止手机监测、核对文件，再用 Ctrl+C 结束。")
    uvicorn.run(create_controller(settings), host="127.0.0.1", port=8766, proxy_headers=False,
                access_log=False, ws="websockets-sansio", ws_max_size=4096, loop="asyncio:SelectorEventLoop",
                ws_per_message_deflate=False, log_level="warning")
