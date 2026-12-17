"""为接口测试创建一次性合成账号，通过模拟收信盒完成注册。"""

import secrets
from uuid import uuid4

AUTH = "/api/v1/auth"


def email():
    return {"channel": "email", "address": f"demo-{uuid4().hex}@example.org"}


def secret():
    return secrets.token_urlsafe(24)


def bearer(response):
    assert response.status_code == 200
    return {"Authorization": "Bearer " + response.json()["access_token"]}


def mobile(data):
    return {**data, "client": "mobile", "device_id": str(uuid4())}


async def proof(api, target, purpose):
    client, mailbox, _ = api
    previous = len(mailbox.sent)
    response = await client.post(f"{AUTH}/challenges", json={**target, "purpose": purpose})
    assert response.status_code == 202 and len(mailbox.sent) == previous + 1
    channel, _, actual, code = mailbox.sent[-1]
    assert actual == purpose and channel == target["channel"]
    assert set(response.json()) == {"challenge_id", "expires_at"}
    return {**target, "challenge_id": response.json()["challenge_id"], "code": code}


async def registered(api, target=None, invitation=None):
    target = target or email()
    body = await proof(api, target, "register")
    password = secret()
    result = await api[0].post(f"{AUTH}/register", json={
        **body, "password": password, "invitation": invitation,
    })
    assert result.status_code == 201
    return {**target, "password": password}, result.json()["account_id"]


async def sign_in(api, credentials):
    return bearer(await api[0].post(f"{AUTH}/login", json=mobile(credentials)))
