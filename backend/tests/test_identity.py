import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from app import health
from app.auth.security import COOKIE, Rejected
from identity_helpers import AUTH, bearer, email, mobile, proof, registered, secret, sign_in

pytestmark = pytest.mark.anyio
ADMIN = "/api/v1/admin"
PHONE = {"channel": "phone", "address": "13800001234"}


async def session_status(client, headers):
    return (await client.get(f"{AUTH}/me", headers=headers)).status_code


@pytest.mark.parametrize("disconnected", [False, True])
async def test_revoked_status_socket_closes_once(monkeypatch, disconnected):
    def expired(ws, after):
        raise Rejected(401, "session_expired", "登录已失效")

    monkeypatch.setattr(health, "updates", expired)
    ws = SimpleNamespace(url=SimpleNamespace(query=""), headers={"origin": "https://roomguard.test"},
                         app=SimpleNamespace(state=SimpleNamespace(
                             settings=SimpleNamespace(origin="https://roomguard.test"))),
                         accept=AsyncMock(), close=AsyncMock())
    if disconnected:
        ws.close.side_effect = health.WebSocketDisconnect(1006)
    await health.state(ws)
    ws.close.assert_awaited_once_with(4401)


@pytest.mark.parametrize("channel", ["phone", "email"])
async def test_two_login_methods_and_account_storage(api, channel):
    client, mailbox, pool = api
    target = PHONE if channel == "phone" else email()
    credentials, account_id = await registered(api, target, "")
    expected = "+86" + target["address"] if channel == "phone" else target["address"]
    assert mailbox.sent[-1][1] == expected
    canonical = {**credentials, "address": expected if channel == "phone" else expected.upper()}
    first = await sign_in(api, canonical)
    challenge = await proof(api, target, "login")
    second = await sign_in(api, challenge)
    assert await session_status(client, first) == await session_status(client, second) == 200
    assert (await client.post(f"{AUTH}/login", json=mobile(challenge))).status_code == 401
    me = await client.get(f"{AUTH}/me", headers=second)
    assert me.json()["account_id"] == account_id and expected not in me.text
    events = await client.get(f"{AUTH}/security-events", headers=first)
    assert "new_device_login" in {item["kind"] for item in events.json()}
    with pool.connection() as db:
        row = db.execute("SELECT * FROM accounts WHERE id = %s", (account_id,)).fetchone()
        assert row["password_hash"].startswith("$argon2id$") and row["address"] == expected
        assert credentials["password"] not in str(row)
        stored = db.execute("SELECT * FROM verification_challenges WHERE id = %s",
                            (challenge["challenge_id"],)).fetchone()
        assert len(stored["code_hash"]) == 32 and stored["consumed_at"]
        assert not {"code", "address", "password"}.intersection(stored)
        sessions = db.execute("SELECT * FROM auth_sessions WHERE account_id = %s",
                              (account_id,)).fetchall()
        assert len(sessions) == 2 and all(len(s["token_hash"]) == 32 for s in sessions)
    previous = len(mailbox.sent)
    duplicate = await client.post(f"{AUTH}/challenges", json={
        "channel": channel, "address": canonical["address"], "purpose": "register",
    })
    assert duplicate.status_code == 202 and len(mailbox.sent) == previous
    replay = await client.post(f"{AUTH}/register", json={
        **credentials, "challenge_id": duplicate.json()["challenge_id"], "code": "000000",
    })
    assert replay.status_code == 401


@pytest.mark.parametrize("same_challenge", [True, False])
async def test_racing_registrations_create_one_account(api, same_challenge):
    client, _, pool = api
    target = email()
    first = await proof(api, target, "register")
    second = first if same_challenge else await proof(api, target, "register")
    results = await asyncio.gather(*[
        client.post(f"{AUTH}/register", json={**body, "password": secret()})
        for body in (first, second)
    ])
    assert sorted(r.status_code for r in results) == [201, 401 if same_challenge else 409]
    with pool.connection() as db:
        assert db.execute("SELECT count(*) AS n FROM accounts WHERE address=%s",
                          (target["address"],)).fetchone()["n"] == 1


async def test_proof_boundaries_limit_and_expiry(api):
    client, _, pool = api
    target = email()
    body = await proof(api, target, "register")
    valid = {**body, "password": secret()}
    wrong = f"{(int(body['code']) + 1) % 1_000_000:06d}"
    assert (await client.post(f"{AUTH}/register", json={**valid, **email()})).status_code == 401
    assert (await client.post(f"{AUTH}/login", json=mobile(body))).status_code == 401
    for _ in range(5):
        response = await client.post(f"{AUTH}/register", json={**valid, "code": wrong})
        assert response.status_code == 401
    assert (await client.post(f"{AUTH}/register", json=valid)).status_code == 401
    expired = await proof(api, target, "register")
    with pool.connection() as db:
        db.execute("UPDATE verification_challenges SET expires_at=now() WHERE id=%s",
                   (expired["challenge_id"],))
        failures = db.execute("SELECT failed_attempts FROM verification_challenges WHERE id=%s",
                              (body["challenge_id"],)).fetchone()
        assert failures["failed_attempts"] == 5
    response = await client.post(f"{AUTH}/register", json={**expired, "password": secret()})
    assert response.status_code == 401
    for _ in range(4):
        await proof(api, target, "register")
    limited = await client.post(f"{AUTH}/challenges", json={**target, "purpose": "register"})
    assert limited.status_code == 429


async def test_password_changes_reset_and_logout_invalidate_sessions_and_codes(api):
    client, _, _ = api
    target = email()
    credentials, _ = await registered(api, target)
    a, b = await sign_in(api, credentials), await sign_in(api, credentials)
    old_proof = await proof(api, target, "login")
    replacement = secret()
    path = f"{AUTH}/password/change"
    wrong = await client.post(path, headers=a, json={
        "current_password": secret(), "new_password": replacement,
    })
    assert wrong.status_code == 401 and await session_status(client, b) == 200
    renewed = bearer(await client.post(path, headers=a, json={
        "current_password": credentials["password"], "new_password": replacement,
    }))
    assert await session_status(client, renewed) == 200
    assert await session_status(client, a) == await session_status(client, b) == 401
    for invalid in (credentials, old_proof):
        assert (await client.post(f"{AUTH}/login", json=mobile(invalid))).status_code == 401
    b = await sign_in(api, {**target, "password": replacement})
    login_proof = await proof(api, target, "login")
    reset = await proof(api, target, "reset")
    assert (await client.post(f"{AUTH}/login", json=mobile(reset))).status_code == 401
    recovery = f"{AUTH}/password/reset"
    mixed = await client.post(recovery, json={**login_proof, "new_password": secret()})
    assert mixed.status_code == 401
    fresh = secret()
    payload = {**reset, "new_password": fresh}
    assert (await client.post(recovery, json=payload)).status_code == 204
    assert (await client.post(recovery, json=payload)).status_code == 401
    assert await session_status(client, renewed) == await session_status(client, b) == 401
    assert (await client.post(f"{AUTH}/login", json=mobile(login_proof))).status_code == 401
    a = await sign_in(api, {**target, "password": fresh})
    b = await sign_in(api, {**target, "password": fresh})
    stop = f"{AUTH}/logout-all"
    assert (await client.post(stop, headers=a, json={"confirm": False})).status_code == 422
    assert await session_status(client, b) == 200
    assert (await client.post(stop, headers=a, json={"confirm": True})).status_code == 204
    assert await session_status(client, a) == await session_status(client, b) == 401


async def test_cookie_origin_logout_and_no_credential_echo(api):
    client, _, _ = api
    credentials, _ = await registered(api)
    mobile_auth = await sign_in(api, credentials)
    login = {**mobile(credentials), "client": "web"}
    hostile = {"Origin": "https://other.test"}
    assert (await client.post(f"{AUTH}/login", json=login, headers=hostile)).status_code == 403
    signed = await client.post(f"{AUTH}/login", json=login)
    assert signed.status_code == 200 and "access_token" not in signed.json()
    cookie = signed.headers["set-cookie"].lower()
    assert all(s in cookie for s in ("secure", "httponly", "samesite=strict", "path=/"))
    assert COOKIE in client.cookies
    assert await session_status(client, {}) == 200
    assert await session_status(client, mobile_auth) == 401
    stop = f"{AUTH}/logout-all"
    assert (await client.post(stop, json={"confirm": True}, headers=hostile)).status_code == 403
    origin = client.headers.pop("origin")
    assert (await client.post(stop, json={"confirm": True})).status_code == 403
    client.headers["origin"] = origin
    assert (await client.post(stop, json={"confirm": True})).status_code == 204
    assert COOKIE not in client.cookies
    assert await session_status(client, mobile_auth) == 401
    bad = {**login, "code": "123456", "is_admin": True}
    response = await client.post(f"{AUTH}/login", json=bad)
    assert response.status_code == 422 and response.headers["cache-control"] == "no-store"
    assert response.json()["request_id"] == response.headers["x-request-id"]
    assert not any(value in response.text for value in (bad["password"], bad["address"], bad["code"]))


async def test_admin_access_disabled_sessions_and_invitation_lifecycle(api):
    client, _, pool = api
    actor, actor_id = await registered(api)
    admin = await sign_in(api, actor)
    assert (await client.get(f"{ADMIN}/accounts", headers=admin)).status_code == 403
    assert (await client.post(f"{ADMIN}/invitations", headers=admin)).status_code == 403
    # 仅在本轮临时库中为合成账号设置管理员角色，产品接口不提供提权。
    with pool.connection() as db:
        db.execute("UPDATE accounts SET is_admin=true WHERE id=%s", (actor_id,))
    created = await client.post(f"{ADMIN}/invitations", headers=admin)
    assert created.status_code == 201
    invitation = created.json()["code"]
    creds, user_id = await registered(api, invitation=invitation)
    first = await sign_in(api, creds)
    target = f"{ADMIN}/accounts/{user_id}"
    assert (await client.patch(target, headers=first, json={"enabled": False})).status_code == 403
    disabled = await client.patch(target, headers=admin, json={"enabled": False})
    assert disabled.status_code == 200
    assert await session_status(client, first) == 401
    assert (await client.post(f"{AUTH}/login", json=mobile(creds))).status_code == 401
    assert (await client.patch(target, headers=admin, json={"enabled": True})).status_code == 200
    assert await session_status(client, first) == 401
    assert await session_status(client, await sign_in(api, creds)) == 200
    page = await client.get(f"{ADMIN}/accounts?limit=1", headers=admin)
    assert len(page.json()["items"]) == 1 and page.json()["next"] is not None
    assert "password_hash" not in page.text and creds["address"] not in page.text
    other = (await client.post(f"{ADMIN}/invitations", headers=admin)).json()
    revoke = f"{ADMIN}/invitations/{other['id']}/revoke"
    assert (await client.post(revoke, headers=admin)).status_code == 204
    listed = await client.get(f"{ADMIN}/invitations", headers=admin)
    assert invitation not in listed.text and other["code"] not in listed.text
    signup = {**await proof(api, email(), "register"), "password": secret()}
    for invalid in (invitation, other["code"]):
        denied = await client.post(f"{AUTH}/register", json={**signup, "invitation": invalid})
        assert denied.status_code == 422
    assert (await client.post(f"{AUTH}/register", json=signup)).status_code == 201


async def test_failed_delivery_and_expired_session(api, monkeypatch):
    client, mailbox, pool = api
    credentials, account_id = await registered(api)
    headers = await sign_in(api, credentials)
    with pool.connection() as db:
        db.execute("UPDATE auth_sessions SET expires_at=now() WHERE account_id=%s", (account_id,))
    assert await session_status(client, headers) == 401
    assert await session_status(client, {}) == 401

    def fail(*args):
        raise TimeoutError("模拟发送超时")

    monkeypatch.setattr(mailbox, "send", fail)
    target = email()
    result = await client.post(f"{AUTH}/challenges", json={**target, "purpose": "register"})
    assert result.status_code == 503 and target["address"] not in result.text
    assert "TimeoutError" not in result.text and "模拟发送超时" not in result.text
    with pool.connection() as db:
        row = db.execute("""SELECT delivered FROM verification_challenges
                            ORDER BY issued_at DESC LIMIT 1""").fetchone()
        assert row["delivered"] is False
