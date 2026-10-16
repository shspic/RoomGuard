from uuid import uuid4
from concurrent.futures import ThreadPoolExecutor

from fastapi import HTTPException
from fastapi.testclient import TestClient
import pytest

from roomguard.main import create_app
from roomguard.schemas import CommandAck, DeviceReport
from conftest import confirmation, connect_report, pair, report


def test_heartbeat_loss_keeps_last_observation_and_deduplicates_alert(rig):
    device = pair(rig)
    body, _ = connect_report(rig, device)
    first = rig.client.get("/v1/devices", headers=rig.owner).json()["devices"][0]
    assert first["state"] == "MONITORING_ONLINE"
    rig.clock.advance(46)
    second = rig.client.get("/v1/devices", headers=rig.owner).json()["devices"][0]
    assert second["state"] == "DEVICE_UNREACHABLE" and not second["actual_is_current"]
    assert second["last_report"] == body
    assert second["desired_state"] == "UNSPECIFIED"
    rig.client.get("/v1/devices", headers=rig.owner)
    events = rig.client.get("/v1/events", headers=rig.owner).json()["events"]
    assert len(events) == 1 and events[0]["kind"] == "DEVICE_UNREACHABLE"
    assert events[0]["data"]["notification"] == "IN_APP_ONLY"


def test_report_sequence_and_retired_boot_cannot_override_new_state(rig):
    device = pair(rig)
    body, generation = connect_report(rig, device)
    store = rig.app.state.store
    with pytest.raises(HTTPException):
        store.report(device["device_id"], DeviceReport.model_validate(body),
                     rig.clock(), rig.app.state.epoch, generation)
    newest = report(rig)
    new_generation = store.start_channel(device["device_id"], DeviceReport.model_validate(newest),
                                         rig.clock(), rig.app.state.epoch)
    with pytest.raises(HTTPException):
        store.report(device["device_id"], DeviceReport.model_validate({**body, "report_seq": 99}),
                     rig.clock(), rig.app.state.epoch, generation)
    with pytest.raises(HTTPException):
        store.start_channel(device["device_id"], DeviceReport.model_validate({**body, "report_seq": 100}),
                            rig.clock(), rig.app.state.epoch)
    store.report(device["device_id"], DeviceReport.model_validate({**newest, "report_seq": 1}),
                 rig.clock(), rig.app.state.epoch, new_generation)


def test_restarting_server_does_not_relabel_old_report_current(rig):
    device = pair(rig)
    connect_report(rig, device)
    restarted = create_app(rig.settings, rig.clock)
    with TestClient(restarted) as client:
        view = client.get("/v1/devices", headers=rig.owner).json()["devices"][0]
        assert view["state"] == "UNKNOWN" and not view["actual_is_current"]
        assert view["last_report"]["capture"] == "CAPTURING"


def test_missing_audio_frames_are_not_healthy_and_permission_claim_is_checked(rig):
    device = pair(rig)
    connect_report(rig, device, report(rig, frame_age_ms=None))
    assert rig.client.get("/v1/devices", headers=rig.owner).json()["devices"][0]["state"] == "UNKNOWN"
    other = pair(rig)
    with pytest.raises(HTTPException):
        connect_report(rig, other, report(rig, microphone="DENIED"))


def test_command_idempotency_and_account_isolation(rig):
    device = pair(rig)
    url = f'/v1/devices/{device["device_id"]}/commands'
    body = {"action": "QUERY_STATUS", "idempotency_key": str(uuid4())}
    first = rig.client.post(url, headers=rig.owner, json=body).json()
    second = rig.client.post(url, headers=rig.owner, json=body).json()
    assert first["command_id"] == second["command_id"] and first["status"] == "SENT"
    assert rig.client.post(url, headers=rig.owner, json={**body, "action": "QUERY_ARCHIVE"}).status_code == 409
    assert rig.client.post(url, headers=rig.other, json=body).status_code == 404
    assert rig.client.get('/v1/commands/' + first["command_id"], headers=rig.other).status_code == 404
    assert rig.client.post(url, headers=rig.owner,
                           json={**body, "action": "START_CAPTURE"}).status_code == 422


def test_stop_requires_confirmation_and_never_fakes_actual_stopped(rig):
    device = pair(rig)
    body, generation = connect_report(rig, device)
    url = f'/v1/devices/{device["device_id"]}/commands'
    command = {"action": "STOP_MONITORING", "idempotency_key": str(uuid4()),
               "capture_session_id": body["capture_session_id"]}
    assert rig.client.post(url, headers=rig.owner, json=command).status_code == 403
    grant = confirmation(rig, device)
    command.update(confirmation=grant, confirmed=True)
    response = rig.client.post(url, headers=rig.owner, json=command)
    assert response.status_code == 201
    view = rig.client.get("/v1/devices", headers=rig.owner).json()["devices"][0]
    assert view["desired_state"] == "STOPPED" and view["state"] == "MONITORING_ONLINE"
    item = response.json()
    store = rig.app.state.store
    for status in ["RECEIVED", "EXECUTING"]:
        store.acknowledge(device["device_id"], CommandAck(type="ack", command_id=item["command_id"],
                          status=status), rig.clock(), rig.app.state.epoch, generation)
    with pytest.raises(HTTPException):
        store.acknowledge(device["device_id"], CommandAck(type="ack", command_id=item["command_id"],
                          status="SUCCEEDED"), rig.clock(), rig.app.state.epoch, generation)
    final = {**body, "report_seq": 1, "capture": "STOPPED"}
    ack = CommandAck(type="ack", command_id=item["command_id"], status="SUCCEEDED", report=final)
    store.acknowledge(device["device_id"], ack, rig.clock(), rig.app.state.epoch, generation)
    assert rig.client.get("/v1/devices", headers=rig.owner).json()["devices"][0]["state"] == "STOPPED"
    assert rig.client.post(url, headers=rig.owner, json=command).json()["command_id"] == item["command_id"]
    assert store.acknowledge(device["device_id"], ack, rig.clock(), rig.app.state.epoch,
                             generation)["status"] == "SUCCEEDED"


def test_timed_out_command_preserves_late_actual_result(rig):
    device = pair(rig)
    _, generation = connect_report(rig, device)
    command = rig.client.post(f'/v1/devices/{device["device_id"]}/commands', headers=rig.owner,
                             json={"action": "QUERY_STATUS", "idempotency_key": str(uuid4())}).json()
    rig.clock.advance(31)
    view = rig.client.get('/v1/commands/' + command["command_id"], headers=rig.owner).json()
    assert view["status"] == "TIMED_OUT"
    ack = CommandAck(type="ack", command_id=command["command_id"], status="SUCCEEDED")
    result = rig.app.state.store.acknowledge(device["device_id"], ack, rig.clock(),
                                            rig.app.state.epoch, generation)
    assert result["status"] == "TIMED_OUT" and result["late_result"]["status"] == "SUCCEEDED"


@pytest.mark.parametrize("capture,microphone", [("STOPPED", "GRANTED"), ("PERMISSION_REQUIRED", "DENIED")])
def test_recovery_cannot_start_stopped_or_unapproved_capture(rig, capture, microphone):
    device = pair(rig)
    body, _ = connect_report(rig, device, report(rig, capture=capture, microphone=microphone))
    response = rig.client.post(f'/v1/devices/{device["device_id"]}/commands', headers=rig.owner, json={
        "action": "RECOVER_CAPTURE", "idempotency_key": str(uuid4()),
        "capture_session_id": body["capture_session_id"],
    })
    assert response.status_code == 409


def test_websocket_uses_device_authority_and_real_acknowledgements(rig):
    device = pair(rig)
    with rig.client.websocket_connect("/v1/device-channel", headers={
        "Authorization": "Bearer " + device["device_token"],
    }) as socket:
        body = report(rig)
        socket.send_json({"type": "hello", "report": body})
        assert socket.receive_json()["type"] == "ready"
        created = rig.client.post(f'/v1/devices/{device["device_id"]}/commands', headers=rig.owner,
                                 json={"action": "QUERY_STATUS", "idempotency_key": str(uuid4())}).json()
        message = socket.receive_json()
        assert message["type"] == "command" and message["status"] == "SENT"
        socket.send_json({"type": "ack", "command_id": created["command_id"], "status": "RECEIVED"})
        assert socket.receive_json()["status"] == "RECEIVED"
        socket.send_json({"type": "report", "report": {**body, "report_seq": 1}})
        assert socket.receive_json()["type"] == "report_accepted"
        socket.send_json({"type": "report", "report": body})
        assert socket.receive_json()["status"] == 409


def test_event_metadata_deduplication_access_and_raw_audio_rejection(rig):
    device = pair(rig)
    headers = {"Authorization": "Bearer " + device["device_token"]}
    event = {"event_id": str(uuid4()), "capture_session_id": str(uuid4()),
             "occurred_at": rig.clock() - 3600, "kind": "SUSPECTED_GLASS_BREAK",
             "confidence": 0.7, "model_version": "synthetic-test"}
    assert rig.client.post("/v1/device/events", headers=headers, json=event).status_code == 201
    assert rig.client.post("/v1/device/events", headers=headers, json=event).status_code == 201
    assert rig.client.post("/v1/device/events", headers=headers,
                           json={**event, "audio": "not-accepted"}).status_code == 422
    assert rig.client.get("/v1/events", headers=rig.other).json()["events"] == []
    assert len(rig.client.get("/v1/events", headers=rig.owner).json()["events"]) == 1
    assert rig.client.patch('/v1/events/' + event["event_id"], headers=rig.other,
                           json={"false_positive": True}).status_code == 404
    assert rig.client.patch('/v1/events/' + event["event_id"], headers=rig.owner,
                           json={"false_positive": True}).status_code == 200


def test_concurrent_command_retries_return_one_command(rig):
    device = pair(rig)
    url = f'/v1/devices/{device["device_id"]}/commands'
    body = {"action": "QUERY_STATUS", "idempotency_key": str(uuid4())}
    def request(_):
        response = rig.client.post(url, headers=rig.owner, json=body)
        assert response.status_code == 201
        return response.json()["command_id"]
    with ThreadPoolExecutor(max_workers=2) as pool:
        ids = list(pool.map(request, range(2)))
    assert ids[0] == ids[1]


def test_old_command_is_invalidated_when_capture_session_changes(rig):
    device = pair(rig)
    body, generation = connect_report(rig, device)
    command = rig.client.post(f'/v1/devices/{device["device_id"]}/commands', headers=rig.owner, json={
        "action": "RECOVER_CAPTURE", "idempotency_key": str(uuid4()),
        "capture_session_id": body["capture_session_id"],
    }).json()
    new = {**body, "report_seq": 1, "capture_session_id": str(uuid4())}
    rig.app.state.store.report(device["device_id"], DeviceReport.model_validate(new),
                               rig.clock(), rig.app.state.epoch, generation)
    result = rig.client.get('/v1/commands/' + command["command_id"], headers=rig.owner).json()
    assert result["status"] == "FAILED" and result["failure_reason"] == "STALE_CAPTURE_SESSION"


def test_chunked_body_cannot_bypass_request_limit(rig):
    response = rig.client.post("/v1/auth/login", content=(b"x" * 20000 for _ in range(2)),
                               headers={"Content-Type": "application/json"})
    assert response.status_code == 413
