from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

from fastapi import HTTPException
from fastapi.testclient import TestClient
import pytest
from sqlalchemy import select
from starlette.websockets import WebSocketDisconnect

from roomguard.config import Settings
from roomguard.models import Device, UserSession
from roomguard.schemas import DeviceReport
from conftest import confirmation, connect_report, pair, report


def test_unpaired_state_and_credentials_are_separate(rig):
    device = pair(rig)
    view = rig.client.get("/v1/devices", headers=rig.owner).json()["devices"][0]
    assert view["state"] == "UNKNOWN" and view["last_report"] is None
    assert view["desired_state"] == "UNSPECIFIED"
    device_headers = {"Authorization": "Bearer " + device["device_token"]}
    assert rig.client.get("/v1/devices", headers=device_headers).status_code == 401
    assert rig.client.get("/v1/devices", headers=rig.other).json()["devices"] == []


def test_cross_account_pairing_and_one_time_consumption(rig):
    code = rig.client.post("/v1/pairings", headers=rig.owner).json()["code"]
    body = {"code": code, "name": "测试", "platform": "ios", "locally_confirmed": True}
    assert rig.client.post("/v1/devices/pair", headers=rig.other, json=body).status_code == 409
    assert rig.client.post("/v1/devices/pair", headers=rig.owner, json=body).status_code == 201
    assert rig.client.post("/v1/devices/pair", headers=rig.owner, json=body).status_code == 409


def test_pairing_requires_confirmation_and_expires(rig):
    code = rig.client.post("/v1/pairings", headers=rig.owner).json()["code"]
    body = {"code": code, "name": "测试", "platform": "ios", "locally_confirmed": False}
    assert rig.client.post("/v1/devices/pair", headers=rig.owner, json=body).status_code == 422
    rig.clock.advance(301)
    body["locally_confirmed"] = True
    assert rig.client.post("/v1/devices/pair", headers=rig.owner, json=body).status_code == 409


def test_pairing_is_atomic_under_concurrent_claims(rig):
    code = rig.client.post("/v1/pairings", headers=rig.owner).json()["code"]
    body = {"code": code, "name": "并发测试", "platform": "android", "locally_confirmed": True}
    def claim(_):
        return rig.client.post("/v1/devices/pair", headers=rig.owner, json=body).status_code
    with ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = sorted(pool.map(claim, range(2)))
    assert outcomes == [201, 409]


def test_browser_cookie_requires_origin_and_csrf(rig):
    login = rig.client.post("/v1/auth/login", headers={"Origin": "http://testserver"}, json={
        "username": "owner", "password": rig.password, "client": "browser",
    })
    assert "access_token" not in login.json()
    assert "HttpOnly" in login.headers.get_list("set-cookie")[0]
    csrf = login.json()["csrf_token"]
    assert rig.client.post("/v1/pairings").status_code == 403
    assert rig.client.post("/v1/pairings", headers={"Origin": "http://testserver"}).status_code == 403
    assert rig.client.post("/v1/pairings", headers={
        "Origin": "https://untrusted.example", "X-CSRF-Token": csrf,
    }).status_code == 403
    assert rig.client.post("/v1/pairings", headers={
        "Origin": "http://testserver", "X-CSRF-Token": csrf,
    }).status_code == 201
    assert rig.client.get("/v1/auth/session").json()["csrf_token"] == csrf


def test_login_is_generic_rate_limited_and_validation_does_not_echo_password(rig):
    response = rig.client.post("/v1/auth/login", json={
        "username": "absent", "password": "incorrect", "client": "mobile",
    })
    assert response.status_code == 401
    assert response.json()["detail"] == "用户名或密码错误"
    for _ in range(4):
        rig.client.post("/v1/auth/login", json={"username": "absent", "password": "bad", "client": "mobile"})
    assert rig.client.post("/v1/auth/login", json={
        "username": "absent", "password": "bad", "client": "mobile",
    }).status_code == 429
    private = "sensitive" * 40
    response = rig.client.post("/v1/auth/login", json={
        "username": "owner", "password": private, "client": "mobile",
    })
    assert response.status_code == 422 and private not in response.text


def test_confirmation_is_bound_to_device_action_session_and_expiry(rig):
    first, second = pair(rig), pair(rig)
    body, _ = connect_report(rig, second)
    grant = confirmation(rig, first)
    command = {"action": "STOP_MONITORING", "idempotency_key": str(uuid4()),
               "capture_session_id": body["capture_session_id"],
               "confirmation": grant, "confirmed": True}
    assert rig.client.post(f'/v1/devices/{second["device_id"]}/commands',
                           headers=rig.owner, json=command).status_code == 403
    grant = confirmation(rig, second, "UNBIND_DEVICE")
    command["confirmation"] = grant
    assert rig.client.post(f'/v1/devices/{second["device_id"]}/commands',
                           headers=rig.owner, json=command).status_code == 403
    rig.clock.advance(121)
    assert rig.client.post(f'/v1/devices/{second["device_id"]}/unbind', headers=rig.owner,
                           json={"confirmation": grant, "confirmed": True}).status_code == 403


def test_unbind_revokes_device_and_pending_commands(rig):
    device = pair(rig)
    queued = rig.client.post(f'/v1/devices/{device["device_id"]}/commands', headers=rig.owner,
                            json={"action": "QUERY_STATUS", "idempotency_key": str(uuid4())}).json()
    grant = confirmation(rig, device, "UNBIND_DEVICE")
    assert rig.client.post(f'/v1/devices/{device["device_id"]}/unbind', headers=rig.owner,
                           json={"confirmation": grant, "confirmed": True}).status_code == 204
    assert rig.client.get("/v1/devices", headers=rig.owner).json()["devices"] == []
    with pytest.raises(HTTPException) as error:
        rig.app.state.store.device_identity(device["device_token"])
    assert error.value.status_code == 401
    with rig.app.state.store.tx() as db:
        from roomguard.models import Command
        assert db.get(Command, queued["command_id"]).failure_reason == "DEVICE_UNBOUND"


def test_logout_revokes_session_and_unused_confirmations(rig):
    device = pair(rig)
    confirmation(rig, device)
    assert rig.client.post("/v1/auth/logout", headers=rig.owner).status_code == 204
    assert rig.client.get("/v1/devices", headers=rig.owner).status_code == 401


def test_prod_cannot_silently_run_sqlite_or_insecure_origins():
    with pytest.raises(ValueError):
        Settings(production=True).validate()
    with pytest.raises(ValueError):
        Settings(production=True, database_url="postgresql+psycopg://unused").validate()


def test_database_stores_token_digests_only(rig):
    device = pair(rig)
    with rig.app.state.store.tx() as db:
        row = db.get(Device, device["device_id"])
        assert row.credential_digest != device["device_token"] and len(row.credential_digest) == 64
        session = db.scalar(select(UserSession))
        assert len(session.digest) == 64


@pytest.mark.parametrize("token", [None, 123, {"token": "invalid"}])
def test_browser_channel_rejects_malformed_csrf_without_server_error(rig, token):
    rig.client.post("/v1/auth/login", headers={"Origin": "http://testserver"}, json={
        "username": "owner", "password": rig.password, "client": "browser",
    })
    with rig.client.websocket_connect("/v1/controller-channel", headers={"Origin": "http://testserver"}) as socket:
        socket.send_json({"csrf_token": token})
        with pytest.raises(WebSocketDisconnect) as error:
            socket.receive_json()
        assert error.value.code == 1008
