from types import SimpleNamespace
from uuid import uuid4
import os

from fastapi.testclient import TestClient
import pytest
from sqlalchemy import create_engine, text
from sqlalchemy.engine import make_url

from roomguard.config import Settings
from roomguard.main import create_app
from roomguard.schemas import DeviceReport


class Clock:
    def __init__(self):
        self.value = 1700000000.0

    def __call__(self):
        return self.value

    def advance(self, seconds):
        self.value += seconds


@pytest.fixture
def rig(tmp_path):
    clock = Clock()
    database_url = "sqlite:///" + (tmp_path / "test.db").as_posix()
    postgres_url = os.environ.get("ROOMGUARD_TEST_DATABASE_URL")
    if postgres_url:
        schema = "rg_test_" + uuid4().hex
        control = create_engine(postgres_url)
        with control.begin() as connection:
            connection.execute(text("CREATE SCHEMA " + schema))
        control.dispose()
        database_url = make_url(postgres_url).update_query_dict(
            {"options": "-csearch_path=" + schema}).render_as_string(hide_password=False)
    settings = Settings(database_url=database_url,
                        trusted_origins=("http://testserver",))
    app = create_app(settings, clock)
    password = "synthetic-test-password-1"
    app.state.store.create_account("owner", password)
    app.state.store.create_account("other", password)
    with TestClient(app) as client:
        first = client.post("/v1/auth/login", json={
            "username": "owner", "password": password, "client": "mobile",
        }).json()
        second = client.post("/v1/auth/login", json={
            "username": "other", "password": password, "client": "mobile",
        }).json()
        yield SimpleNamespace(app=app, client=client, clock=clock, settings=settings,
                              password=password,
                              owner={"Authorization": "Bearer " + first["access_token"]},
                              other={"Authorization": "Bearer " + second["access_token"]})


def pair(rig, headers=None):
    headers = headers or rig.owner
    code = rig.client.post("/v1/pairings", headers=headers).json()["code"]
    response = rig.client.post("/v1/devices/pair", headers=headers, json={
        "code": code, "name": "合成测试设备", "platform": "android", "locally_confirmed": True,
    })
    assert response.status_code == 201
    return response.json()


def report(rig, seq=0, **changes):
    body = {"boot_id": str(uuid4()), "capture_session_id": str(uuid4()), "report_seq": seq,
            "capture": "CAPTURING", "storage": "WRITING", "media": "IDLE",
            "microphone": "GRANTED", "network": "ONLINE", "frame_age_ms": 20,
            "write_age_ms": 20, "observed_at": rig.clock(), "error": None}
    body.update(changes)
    return body


def connect_report(rig, device, body=None):
    body = body or report(rig)
    generation = rig.app.state.store.start_channel(
        device["device_id"], DeviceReport.model_validate(body), rig.clock(), rig.app.state.epoch)
    return body, generation


def confirmation(rig, device, action="STOP_MONITORING", headers=None):
    response = rig.client.post("/v1/auth/confirmations", headers=headers or rig.owner, json={
        "device_id": device["device_id"], "action": action, "password": rig.password,
    })
    assert response.status_code == 201
    return response.json()["confirmation"]
