"""用合成的手机和浏览器会话检查配对、权限与最后状态。"""

import asyncio
import secrets
from datetime import UTC, datetime, timedelta
from uuid import uuid4

import pytest

from identity_helpers import AUTH, bearer, mobile, registered, sign_in

pytestmark = pytest.mark.anyio
DEVICES = "/api/v1/devices"
PAIRINGS = f"{DEVICES}/pairings"
PHONE = {"name": "房间手机", "platform": "android", "role": "monitor"}


async def start(client, headers, **fields):
    response = await client.post(PAIRINGS, headers=headers, json={**PHONE, **fields})
    assert response.status_code == 201
    assert response.headers["cache-control"] == "no-store"
    return response.json()


async def confirm(client, headers, offer, **fields):
    return await client.post(
        f"{PAIRINGS}/{offer['pairing_id']}/confirm", headers=headers,
        json={"proof": offer["proof"], "confirm": True, **fields},
    )


async def pair(client, headers, **fields):
    response = await confirm(client, headers, await start(client, headers, **fields))
    assert response.status_code == 200
    return response.json()


def report(device, sequence=1, observed=None, **status):
    moment = observed or datetime.now(UTC)
    return {
        "device_key": device["device_key"], "sequence": sequence, "observed_at": moment.isoformat(),
        "snapshot": {"capture": "capturing", "writing": "writing", "transmission": "local_only",
                     "sound_alert": "off", "last_reliable_write_at": moment.isoformat(), **status},
    }


async def test_confirm_on_phone_then_read_and_unbind_from_web(api):
    client, _, pool = api
    credentials, _ = await registered(api)
    phone = await sign_in(api, credentials)
    offer = await start(client, phone, name="  房间手机  ")
    assert offer["name"] == PHONE["name"]
    assert (await client.get(DEVICES, headers=phone)).json()["items"] == []
    assert (await confirm(client, phone, offer, confirm=False)).status_code == 422
    with pool.connection() as db:
        pending = db.execute("SELECT * FROM devices WHERE pairing_id=%s",
                             (offer["pairing_id"],)).fetchone()
        assert len(pending["proof_hash"]) == 32 and offer["proof"] not in str(pending)
        assert pending["paired_at"] is None
    confirmed = await confirm(client, phone, offer)
    assert confirmed.status_code == 200
    device = confirmed.json()
    assert "proof" not in device and len(device["device_key"]) == 43
    base = f"{DEVICES}/{device['device_id']}"
    with pool.connection() as db:
        row = db.execute("SELECT * FROM devices WHERE id=%s", (device["device_id"],)).fetchone()
        assert row["proof_hash"] is None and row["session_hash"] is None
        assert len(row["device_key_hash"]) == 32 and device["device_key"] not in str(row)

    # 浏览器使用 Cookie，结束该段操作后再切回手机的独立令牌。
    result = await client.post(f"{AUTH}/login", json={**mobile(credentials), "client": "web"})
    assert result.status_code == 200
    assert (await client.post(PAIRINGS, json=PHONE)).status_code == 403
    assert (await confirm(client, {}, offer)).status_code == 403
    listing = await client.get(DEVICES)
    assert listing.json()["items"][0]["device_id"] == device["device_id"]
    assert listing.json()["items"][0]["connection"] == "unknown"
    status = await client.get(f"{base}/status")
    assert status.json()["last_snapshot"] is None and status.json()["last_report_at"] is None
    assert status.json()["current"]["capture"] == status.json()["playback"] == "unknown"
    for response in (listing, status):
        assert device["device_key"] not in response.text and "proof" not in response.text
        assert "installation_id" not in response.text and "account_id" not in response.text
    assert (await client.post(f"{base}/reports", json=report(device))).status_code == 403
    assert (await client.post(f"{base}/unbind", json={"confirm": False})).status_code == 422
    assert (await client.post(f"{base}/unbind", json={"confirm": True})).status_code == 401
    assert (await client.post(f"{base}/unbind", json={"confirm": True,
        "current_password": credentials["password"]})).status_code == 204
    assert (await client.get(DEVICES)).json()["items"] == []
    assert (await client.get(f"{base}/status")).status_code == 404
    client.cookies.clear()
    with pool.connection() as db:
        row = db.execute("SELECT * FROM devices WHERE id=%s", (device["device_id"],)).fetchone()
        assert row["revoked_at"] and row["device_key_hash"] is None
    events = (await client.get(f"{AUTH}/security-events", headers=phone)).json()
    assert {"device_paired", "device_unbound"} <= {item["kind"] for item in events}


async def test_proof_is_single_use_bound_to_session_and_expires(api):
    client, _, pool = api
    credentials, _ = await registered(api)
    login = mobile(credentials)
    phone = bearer(await client.post(f"{AUTH}/login", json=login))
    same_id = bearer(await client.post(f"{AUTH}/login", json=login))
    other_phone = await sign_in(api, credentials)
    first = await start(client, phone)
    assert (await client.post(PAIRINGS, headers=same_id, json=PHONE)).status_code == 409
    second = await start(client, phone)
    assert (await confirm(client, phone, first)).status_code == 404
    for wrong in (same_id, other_phone):
        assert (await confirm(client, wrong, second)).status_code == 404
    assert (await confirm(client, phone, second, proof=first["proof"])).status_code == 404
    with pool.connection() as db:
        db.execute("UPDATE devices SET expires_at=now() WHERE pairing_id=%s",
                   (second["pairing_id"],))
    assert (await confirm(client, phone, second)).status_code == 404
    fresh = await start(client, same_id)
    results = await asyncio.gather(confirm(client, same_id, fresh), confirm(client, same_id, fresh))
    assert sorted(r.status_code for r in results) == [200, 404]
    assert (await confirm(client, same_id, fresh)).status_code == 404
    assert (await client.post(PAIRINGS, headers=same_id, json=PHONE)).status_code == 409
    assert len((await client.get(DEVICES, headers=phone)).json()["items"]) == 1


async def test_cross_account_even_admin_and_same_installation_cannot_access(api):
    client, _, pool = api
    owner, _ = await registered(api)
    other, other_id = await registered(api)
    login = mobile(owner)
    phone = bearer(await client.post(f"{AUTH}/login", json=login))
    stranger = bearer(await client.post(f"{AUTH}/login", json={**login, **other}))
    offer = await start(client, phone)
    assert (await confirm(client, stranger, offer)).status_code == 404
    with pool.connection() as db:
        db.execute("UPDATE accounts SET is_admin=true WHERE id=%s", (other_id,))
    assert (await confirm(client, stranger, offer)).status_code == 404
    device = (await confirm(client, phone, offer)).json()
    base = f"{DEVICES}/{device['device_id']}"
    assert (await client.get(DEVICES, headers=stranger)).json()["items"] == []
    for headers, denied in (({}, 401), (stranger, 404)):
        assert (await client.get(f"{base}/status", headers=headers)).status_code == denied
        posted = await client.post(f"{base}/reports", headers=headers, json=report(device))
        assert posted.status_code == denied and device["device_key"] not in posted.text
        unbound = await client.post(f"{base}/unbind", headers=headers, json={"confirm": True})
        assert unbound.status_code == denied
    assert (await client.get(f"{base}/status", headers=phone)).json()["last_snapshot"] is None
    independent = await pair(client, stranger)
    assert independent["device_id"] != device["device_id"]


async def test_reports_require_device_key_and_revocation_survives_repairing(api):
    client, _, _ = api
    credentials, _ = await registered(api)
    login = mobile(credentials)
    phone = bearer(await client.post(f"{AUTH}/login", json=login))
    device = await pair(client, phone)
    base = f"{DEVICES}/{device['device_id']}"
    wrong_phone = await sign_in(api, credentials)
    body = report(device)
    assert (await client.post(f"{base}/reports", headers=wrong_phone, json=body)).status_code == 404
    assert (await client.post(f"{base}/reports", headers=phone, json={
        **body, "device_key": secrets.token_urlsafe(32),
    })).status_code == 404
    assert (await client.post(f"{base}/reports", headers=phone, json=body)).status_code == 200
    assert (await client.post(f"{AUTH}/logout-all", headers=phone, json={"confirm": True})).status_code == 204
    assert (await client.get(f"{base}/status", headers=phone)).status_code == 401
    assert (await client.post(f"{base}/reports", headers=phone, json=report(device, 2))).status_code == 401
    relogin = bearer(await client.post(f"{AUTH}/login", json=login))
    assert (await client.post(f"{base}/reports", headers=relogin, json=report(device, 2))).status_code == 200
    undo = {"confirm": True, "device_key": device["device_key"]}
    assert (await client.post(f"{base}/unbind", headers=relogin, json=undo)).status_code == 204
    replacement = await pair(client, relogin)
    new_base = f"{DEVICES}/{replacement['device_id']}"
    assert base != new_base and replacement["device_key"] != device["device_key"]
    assert (await client.get(f"{base}/status", headers=relogin)).status_code == 404
    assert (await client.post(f"{base}/unbind", headers=relogin, json=undo)).status_code == 404
    for url in (base, new_base):
        assert (await client.post(f"{url}/reports", headers=relogin, json=report(device, 3))).status_code == 404
    assert (await client.get(f"{new_base}/status", headers=relogin)).json()["last_snapshot"] is None


async def test_status_preserves_last_evidence_and_rejects_old_sequences(api):
    client, _, pool = api
    credentials, _ = await registered(api)
    phone = await sign_in(api, credentials)
    viewer = await sign_in(api, credentials)
    device = await pair(client, phone)
    base = f"{DEVICES}/{device['device_id']}"
    reports = f"{base}/reports"
    url = f"{base}/status"
    first = report(device, 11, writing="storage_full")
    accepted = await client.post(reports, headers=phone, json=first)
    assert accepted.status_code == 200
    response = (await client.get(url, headers=viewer)).json()
    assert response["connection"] == "online" and response["source"] == "device_report"
    assert response["current"]["capture"] == "capturing" and response["playback"] == "unknown"
    assert response["last_issue"] == "storage_full" and "空间" in response["next_step"]
    assert response["last_report_at"] == accepted.json()["received_at"]
    assert response["last_connected_at"] == response["last_report_at"]
    for seq in (11, 10):
        delayed = await client.post(reports, headers=phone, json=report(device, seq))
        assert delayed.status_code == 409
    assert (await client.get(url, headers=viewer)).json() == response
    # 只调整本次隔离库的接收时间，模拟超过心跳阈值，不冒充真机断网。
    with pool.connection() as db:
        db.execute("""UPDATE device_status SET received_at=now()-interval '46 seconds',
                      connected_at=now()-interval '46 seconds' WHERE device_id=%s""",
                   (device["device_id"],))
    lost = (await client.get(url, headers=viewer)).json()
    assert lost["connection"] == "lost" and lost["current"]["capture"] == "unknown"
    assert lost["current"]["writing"] == "unknown" and lost["last_snapshot"] == response["current"]
    assert lost["observed_at"] == response["observed_at"]
    assert (await client.get(DEVICES, headers=viewer)).json()["items"][0]["connection"] == "lost"
    resumed = await client.post(reports, headers=phone, json=report(device, 12))
    live = (await client.get(url, headers=viewer)).json()
    assert live["connection"] == "online" and live["current"]["writing"] == "writing"
    assert live["last_connected_at"] == resumed.json()["received_at"]
    assert live["last_issue_at"] == response["observed_at"] and live["last_issue"] == "storage_full"
    skew = report(device, 13, observed=datetime.now(UTC) - timedelta(minutes=5))
    assert (await client.post(reports, headers=phone, json=skew)).status_code == 200
    skewed = (await client.get(url, headers=viewer)).json()
    assert skewed["current"]["capture"] == "unknown" and "时钟" in skewed["next_step"]


async def test_list_cursor_role_validation_and_redaction(api):
    client, _, _ = api
    credentials, _ = await registered(api)
    first = await sign_in(api, credentials)
    second = await sign_in(api, credentials)
    for invalid in ({"name": "  "}, {"platform": "windows"}, {"role": "admin"},
                    {"name": "手机\x00"}, {"account_id": str(uuid4())}):
        rejected = await client.post(PAIRINGS, headers=first, json={**PHONE, **invalid})
        assert rejected.status_code == 422
    monitor = await pair(client, first)
    control = await pair(client, second, platform="ios", role="controller", name="主控")
    page = (await client.get(f"{DEVICES}?limit=1", headers=first)).json()
    assert len(page["items"]) == 1 and page["next"] == page["items"][0]["device_id"]
    next_page = (await client.get(DEVICES, params={"after": page["next"], "limit": 1},
                                  headers=first)).json()
    assert next_page["next"] is None
    ids = {page["items"][0]["device_id"], next_page["items"][0]["device_id"]}
    assert ids == {monitor["device_id"], control["device_id"]}
    url = f"{DEVICES}/{control['device_id']}/reports"
    assert (await client.post(url, headers=second, json=report(control))).status_code == 403
    url = f"{DEVICES}/{monitor['device_id']}/reports"
    for body in (report(monitor, 0), report(monitor, last_reliable_write_at=None),
                 report(monitor, last_reliable_write_at=(datetime.now(UTC) + timedelta(days=1)).isoformat()),
                 {**report(monitor), "observed_at": "2026-01-01T00:00:00"},
                 {**report(monitor), "playback": "playing"}):
        response = await client.post(url, headers=first, json=body)
        assert response.status_code == 422 and monitor["device_key"] not in response.text


async def test_session_revocation_cancels_pending_confirmation(api):
    client, _, _ = api
    credentials, _ = await registered(api)
    login = mobile(credentials)
    phone = bearer(await client.post(f"{AUTH}/login", json=login))
    offer = await start(client, phone)
    await client.post(f"{AUTH}/logout-all", headers=phone, json={"confirm": True})
    assert (await confirm(client, phone, offer)).status_code == 401
    current = bearer(await client.post(f"{AUTH}/login", json=login))
    assert (await confirm(client, current, offer)).status_code == 404
    assert (await pair(client, current))["role"] == "monitor"

async def test_only_bound_phone_changes_role_and_late_report_cannot_revive(api):
    client, _, pool = api
    credentials, owner = await registered(api)
    login = mobile(credentials)
    phone = bearer(await client.post(f"{AUTH}/login", json=login))
    device = await pair(client, phone)
    base = f"{DEVICES}/{device['device_id']}"
    proof = {"device_key": device["device_key"]}
    change = {**proof, "role": "controller", "role_version": 0, "confirm": True}
    assert (await client.post(f"{base}/reports", json=report(device), headers=phone)).status_code == 200
    assert (await client.post(f"{base}/role", json={**change, "confirm": False}, headers=phone)).status_code == 422
    other = await sign_in(api, credentials)
    assert (await client.post(f"{base}/role", json=change, headers=other)).status_code == 404
    assert (await client.post(f"{base}/verify", json={"device_key": "x"*43}, headers=phone)).status_code == 404
    assert (await client.get(DEVICES, headers={**phone, "X-RoomGuard-Account": str(uuid4())})).status_code == 401
    switched = await client.post(f"{base}/role", json=change, headers=phone)
    assert switched.status_code == 200 and switched.json()["role_version"] == 1
    assert "device_key" not in switched.text and "hash" not in switched.text
    assert (await client.post(f"{base}/role", json=change, headers=phone)).status_code == 409
    assert (await client.get(f"{base}/status", headers=phone)).json()["current"]["writing"] == "unknown"
    assert (await client.post(f"{base}/reports", json=report(device, 2), headers=phone)).status_code == 403
    restored = await client.post(f"{base}/role", json={**change, "role": "monitor", "role_version": 1}, headers=phone)
    assert restored.json()["last_sequence"] == 1 and restored.json()["role_version"] == 2
    assert (await client.post(f"{base}/reports", json=report(device, 2), headers=phone)).status_code == 409
    assert (await client.post(f"{base}/reports", json={**report(device, 2), "role_version": 2}, headers=phone)).status_code == 200
    assert (await client.post(f"{base}/verify", json=proof, headers=phone)).json()["last_sequence"] == 2
    with pool.connection() as db:
        assert db.execute("SELECT count(*) AS n FROM security_events WHERE account_id=%s AND kind='device_role_changed'",
                          (owner,)).fetchone()["n"] == 2
    assert (await client.post(f"{base}/unbind", json={"confirm": True, **proof}, headers=phone)).status_code == 204
    assert (await client.post(f"{base}/verify", json=proof, headers=phone)).status_code == 404
