"""只使用本次测试创建的 PostgreSQL 容器，忽略主机业务库配置。"""

import os
import secrets
import subprocess
import time
from uuid import uuid4

import httpx
import psycopg
import pytest

from app.auth.security import Settings
from app.database import migrate
from app.main import create_app

ORIGIN = "https://roomguard.test"


def docker(*args, env=None):
    result = subprocess.run(["docker", *args], env=env, text=True, check=True,
                            stdout=subprocess.PIPE, timeout=45)
    return result.stdout.strip()


@pytest.fixture(scope="session")
def database():
    name = f"roomguard-test-{uuid4().hex[:12]}"
    password = secrets.token_urlsafe(32)
    container = docker(
        "run", "--detach", "--rm", "--pull=never", "--name", name,
        "--tmpfs", "/var/lib/postgresql/data", "--publish", "127.0.0.1::5432",
        "--env", "POSTGRES_PASSWORD", "--env", "POSTGRES_DB=roomguard_test", "postgres:17",
        env={**os.environ, "POSTGRES_PASSWORD": password},
    )
    try:
        endpoint = docker("port", container, "5432/tcp")
        assert endpoint.startswith("127.0.0.1:")
        port = int(endpoint.split(":")[1])
        url = f"postgresql://postgres:{password}@127.0.0.1:{port}/roomguard_test"
        for _ in range(60):
            try:
                with psycopg.connect(url, connect_timeout=2) as db:
                    assert db.info.dbname == "roomguard_test"
                    print("隔离数据库已就绪，PostgreSQL", db.info.server_version)
                break
            except psycopg.OperationalError:
                time.sleep(0.5)
        else:
            pytest.fail("本轮隔离数据库未就绪")
        migrate(url)
        migrate(url)
        yield url
    finally:
        docker("stop", "--timeout", "10", container)
        print("本轮临时 PostgreSQL 已停止")


@pytest.fixture
def anyio_backend():
    return "asyncio"


class Mailbox:
    def __init__(self):
        self.sent = []

    def send(self, channel, address, purpose, ref):
        code = f"{secrets.randbelow(1_000_000):06d}"
        self.sent.append((channel, address, purpose, code))
        return code


@pytest.fixture
async def api(database):
    mailbox = Mailbox()
    app = create_app(Settings(database, secrets.token_bytes(32), ORIGIN), sender=mailbox)
    async with app.router.lifespan_context(app):
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url=ORIGIN, headers={"Origin": ORIGIN},
        ) as client:
            yield client, mailbox, app.state.pool
