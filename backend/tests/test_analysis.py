"""合成账号、受控 HTTP 传输、合成 WAV 与真实 Windows 当前用户 DPAPI。"""

import asyncio
import hashlib
import io
import json
import os
import secrets
import time
import wave
from threading import Event
from uuid import UUID, uuid4

import httpx
import pytest

from app.analysis import providers, vault
from app.auth.security import Rejected
from identity_helpers import AUTH, registered, sign_in
from test_devices import pair

pytestmark = [pytest.mark.anyio, pytest.mark.skipif(os.name != "nt", reason="凭据和分析限定 Windows")]
BASE = "/api/v1/analysis"


@pytest.fixture
def simulated(monkeypatch, tmp_path):
    calls = []

    def handle(request):
        calls.append(request)
        if request.method == "GET":
            return httpx.Response(200, json={"data": [], "models": []})
        if request.url.path.endswith("/audio/transcriptions"):
            return httpx.Response(200, json={"text": "请帮忙"})
        if request.url.host == "api.anthropic.com":
            return httpx.Response(200, json={"content": [{"type": "text", "text": "示例"}]})
        if request.url.host == "generativelanguage.googleapis.com":
            return httpx.Response(200, json={"candidates": [{"content": {"parts": [{"text": "示例"}]}}]})
        return httpx.Response(200, json={"choices": [{"message": {"content": "示例"}}]})

    monkeypatch.setattr(providers, "client", lambda _: httpx.Client(transport=httpx.MockTransport(handle)))
    monkeypatch.setattr(providers, "local_model", lambda: "test-model")
    monkeypatch.setattr(vault, "key_path", lambda version: tmp_path / (version.hex + ".bin"))
    return calls


async def login(api):
    user, owner = await registered(api)
    device = str(uuid4())
    response = await api[0].post(AUTH + "/login", json={**user, "client": "web", "device_id": device})
    assert response.status_code == 200
    return owner, device, user


def sample(offset=0):
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as file:
        file.setparams((1, 2, 16000, 0, "NONE", ""))
        file.writeframes(bytes([offset, 0]) * 16_000)
    return buffer.getvalue()


def plan(source, count=1, **extra):
    start = int(time.time() * 1000) - 1_800_000
    return {"kind": "self", "source": source, "start_ms": start, "end_ms": start+900000,
            "period_minutes": 15, "speech": "local", "speech_model": "test-model",
            "writer": "local", "writer_model": "extract-v1", "text_granted": False, "notify": True,
            "watch": ["帮忙"], "windows_granted": True, "cloud_audio_granted": False, "expires_minutes": 30,
            "items": [{"clip_id": str(uuid4()), "start_ms": start+2000*i, "samples": 16_000,
                       "sha256": hashlib.sha256(sample(i)).hexdigest()} for i in range(count)], **extra}


async def create(client, body):
    response = await client.post(BASE + "/jobs", json=body)
    assert response.status_code == 201, response.text
    return BASE + "/jobs/" + response.json()["id"]


async def key(client, provider="openai", old=None):
    url = BASE + "/keys/" + provider
    secret = secrets.token_urlsafe(32)
    saved = await client.post(url, json={"secret": secret, "version": old})
    assert saved.status_code == 200 and secret not in saved.text
    version = saved.json()["version"]
    verified = await client.post(url + "/verify", json={"version": version})
    assert verified.json()["status"] == "verified"
    return version, secret


def upload(url, body, index=0):
    return url + "/audio/" + body["items"][index]["clip_id"]


async def test_key_lifecycle_and_minimum_requests(api, simulated, caplog):
    client, _, pool = api
    assert (await client.get(BASE + "/config")).status_code == 401
    owner, _, user = await login(api)
    for provider, root in providers.HOSTS.items():
        simulated.clear()
        version, secret = await key(client, provider)
        assert len(simulated) == 1
        req = simulated[0]
        assert req.method == "GET" and str(req.url) == root + "/models" and not req.content
        assert secret in " ".join(req.headers.values())
        result = await client.get(BASE + "/config")
        assert secret not in result.text and secret[-4:] in result.text and secret not in caplog.text
        cipher = vault.key_path(UUID(version)).read_bytes()
        assert secret.encode() not in cipher
        with pytest.raises(Rejected):
            vault.load_key(uuid4(), provider, UUID(version))
        with pool.connection() as db:
            row = db.execute("SELECT * FROM analysis_keys WHERE version=%s", (version,)).fetchone()
            assert str(row["account_id"]) == owner and secret not in str(row)
            assert set(row) == {"account_id", "provider", "version", "mask", "status"}
        assert providers.generate(provider, "model-id", secret, ["普通句子"]) == "示例"
        assert len(simulated) == 2 and simulated[-1].method == "POST"
        assert secret.encode() not in simulated[-1].content
        removed = await client.post(BASE + "/keys/" + provider + "/remove",
                                    json={"version": version, "current_password": user["password"]})
        assert removed.status_code == 204 and not vault.key_path(UUID(version)).exists()
    print("七种凭据均完成保存、一次无正文验证、模拟文本生成、跨账号解密拒绝及验证移除")


async def test_local_cycle_isolated_recovery_hits_and_erase(api, simulated, monkeypatch):
    client, _, pool = api
    owner, device, user = await login(api)
    calls = []

    def recognize(_, data):
        calls.append(data[-2])
        if calls == [0, 1]:
            raise providers.ModelFailure("额度不足")
        return [{"start": 0.125, "end": 0.875, "text": "帮忙" if not data[-2] else "普通句子"}]

    monkeypatch.setattr(providers, "recognize", recognize)
    body = plan(device, 2)
    assert (await client.post(BASE + "/jobs", json={**body, "windows_granted": False})).status_code == 403
    assert (await client.post(BASE + "/jobs", json={**body, "source": str(uuid4())})).status_code == 403
    url = await create(client, body)
    assert (await client.post(upload(url, body), content=sample(1))).status_code == 422
    assert (await client.post(upload(url, body), content=sample())).status_code == 202
    row = (await client.get(url)).json()
    assert len(row["alerts"]) == 1 and row["periods"][0]["status"] == "waiting"
    alert = row["alerts"][0]
    assert alert["start_ms"] == body["start_ms"] + 125 and alert["notified_at"]
    assert (await client.get(BASE + "/notice")).json() == {"notified_at": alert["notified_at"]}
    assert row["items"][0]["lines"][0]["polished"] == "帮忙。"
    await client.post(url + "/action", json={"action": "pause"})
    assert (await client.post(upload(url, body, 1), content=sample(1))).status_code == 403
    await client.post(url + "/action", json={"action": "resume"})
    await client.post(upload(url, body, 1), content=sample(1))
    row = (await client.get(url)).json()
    assert row["items"][1]["status"] == "failed"
    await client.post(url + "/action", json={"action": "summarize"})
    assert (await client.get(url)).json()["periods"][0]["covered_ms"] == 1000
    await client.post(url + "/action", json={"action": "resume"})
    await client.post(upload(url, body, 1), content=sample(1))
    await client.post(upload(url, body), content=sample())
    row = (await client.get(url)).json()
    assert row["periods"][0]["covered_ms"] == 2000 and len(row["periods"][0]["gaps"]) == 2
    assert "普通句子" in row["periods"][0]["summary"]
    assert len(row["alerts"]) == 1 and row["alerts"][0] == alert
    again = await create(client, body)
    reused = (await client.get(again)).json()
    assert reused["periods"][0]["request_id"] == row["periods"][0]["request_id"]
    assert calls == [0, 1, 1] and simulated == []
    with pool.connection() as db:
        saved = db.execute("SELECT * FROM analysis_tasks WHERE account_id=%s", (owner,)).fetchall()
        assert all("帮忙".encode() not in item["result"] for item in saved)
        assert db.execute("SELECT count(*) AS n FROM analysis_hits WHERE account_id=%s", (owner,)).fetchone()["n"] == 1
    erase = url + "/erase/" + body["items"][0]["clip_id"]
    assert (await client.post(erase, json={"current_password": "wrong"})).status_code == 403
    assert (await client.post(erase, json={"current_password": user["password"]})).status_code == 204
    clean = (await client.get(again)).json()
    assert not clean["items"][0]["lines"] and not clean["alerts"] and not clean["periods"][0]["summary"]
    assert (await client.get(BASE + "/notice")).json() == {"notified_at": None}
    with pool.connection() as db:
        versions = db.execute("""SELECT state,result FROM analysis_tasks WHERE account_id=%s
                                AND purpose='text'""", (owner,)).fetchall()
        assert len(versions) == 2 and all(v["state"] == "deleted" and v["result"] is None for v in versions)
    new = (await client.get(await create(client, body))).json()
    assert [i["status"] for i in new["items"]] == ["ready", "done"]
    assert (await client.get(url)).json()["items"][0]["status"] == "deleted"
    client.cookies.clear()
    await login(api)
    assert (await client.get(url)).status_code == 404
    assert (await client.post(upload(url, body), content=sample())).status_code == 404
    print("15 分钟周期实测覆盖 2 秒，2 处缺口；片段顺序 0、1、1，立即命中一次，恢复仅重做失败段")


async def test_cloud_audio_timeout_rotation_no_resend(api, simulated, monkeypatch):
    client = api[0]
    _, device, _ = await login(api)
    version, _ = await key(client)
    body = plan(device, speech="openai", speech_model="gpt-transcribe", speech_key=version)
    assert (await client.post(BASE + "/jobs", json=body)).status_code == 403
    body["cloud_audio_granted"] = True
    url = await create(client, body)

    def timeout(req):
        simulated.append(req)
        raise httpx.ReadTimeout("模拟请求已发出但结果不明")

    with monkeypatch.context() as patch:
        patch.setattr(providers, "client", lambda _: httpx.Client(transport=httpx.MockTransport(timeout)))
        await client.post(upload(url, body), content=sample())
        await client.post(url + "/action", json={"action": "resume"})
        await client.post(upload(url, body), content=sample())
    row = (await client.get(url)).json()["items"][0]
    assert row["status"] == "pending" and row["request_id"] and row["attempts"] == 1
    assert len(simulated) == 2 and sample() in simulated[-1].content
    version2, _ = await key(client, old=version)
    assert (await client.post(upload(url, body), content=sample())).status_code == 403
    assert (await client.post(BASE + "/jobs", json={**body, "speech_key": version2})).status_code == 409
    print("受理不明时模拟转写请求 1 次，重复提交、恢复、替换 Key 均未重发")


async def test_local_speech_cloud_text_and_revoke(api, simulated, monkeypatch):
    client = api[0]
    _, device, _ = await login(api)
    version, _ = await key(client)
    monkeypatch.setattr(providers, "recognize", lambda *_: [{"start": 0, "end": 1, "text": "练习文字"}])
    body = plan(device, writer="openai", writer_model="test", writer_key=version)
    assert (await client.post(BASE + "/jobs", json=body)).status_code == 403
    body["text_granted"] = True
    url = await create(client, body)
    await client.post(upload(url, body), content=sample())
    assert len(simulated) == 2 and "练习文字" in json.loads(simulated[1].content)["messages"][1]["content"]
    assert sample() not in simulated[1].content and device.encode() not in simulated[1].content
    assert "帮忙" not in simulated[1].content.decode()
    await client.post(url + "/action", json={"action": "revoke_audio"})
    assert (await client.post(upload(url, body), content=sample())).status_code == 403
    assert (await client.post(url + "/action", json={"action": "summarize"})).status_code == 200
    assert len(simulated) == 2
    await client.post(url + "/action", json={"action": "revoke_text"})
    assert (await client.post(url + "/action", json={"action": "summarize"})).status_code == 403


async def test_phone_private_authorization_and_diagnostic_metadata(api, simulated, monkeypatch):
    client, _, pool = api
    user, _ = await registered(api)
    headers = await sign_in(api, user)
    linked = await pair(client, headers)
    source = linked["device_id"]
    url = BASE + "/phone/" + source
    body = plan(source)
    phone = {**body["items"][0], "device_key": linked["device_key"], "granted": False}
    assert (await client.post(url, json=phone, headers=headers)).status_code == 403
    phone["granted"] = True
    res = await client.post(url, json=phone, headers=headers)
    assert res.status_code == 201
    job = BASE + "/jobs/" + res.json()["id"]
    assert (await client.post(upload(job, body), content=sample(), headers=headers)).status_code == 403
    monkeypatch.setattr(providers, "recognize", lambda *_: [{"start": 0, "end": 1, "text": "仅限本机"}])
    proof = {**headers, "X-RoomGuard-Device-Key": linked["device_key"]}
    assert (await client.post(upload(job, body), content=sample(), headers=proof)).status_code == 202
    assert (await client.get(job, headers=headers)).json()["items"][0]["status"] == "done"
    assert simulated == []
    with pool.connection() as db:
        db.execute("""INSERT INTO health_events(device_id, kind, at) VALUES (%s,'lost',to_timestamp(%s))""",
                   (source, body["start_ms"] // 1000 + 1))
    await client.post(AUTH + "/login", json={**user, "client": "web", "device_id": str(uuid4())})
    version, _ = await key(client)
    fields = {k: body[k] for k in ("source", "start_ms", "end_ms")}
    preview = (await client.post(BASE + "/diagnosis/preview", json=fields)).json()
    assert len(preview["events"]) == 1
    auth = {**fields, "digest": preview["digest"], "writer": "openai", "writer_model": "test",
            "writer_key": version, "text_granted": True, "expires_minutes": 15}
    assert (await client.post(BASE + "/diagnosis", json={**auth, "digest": "a"*64})).status_code == 409
    assert (await client.post(BASE + "/diagnosis", json=auth)).status_code == 201
    sent = json.loads(json.loads(simulated[1].content)["messages"][1]["content"])
    assert sent == preview["events"] and source not in str(sent)
    assert set(sent[0]) == {"at", "kind", "confidence", "false_alarm"}
    assert len(simulated) == 2
    with pool.connection() as db:
        db.execute("UPDATE devices SET revoked_at=now(),device_key_hash=NULL WHERE id=%s", (source,))
    assert (await client.get(job)).status_code == 404
    assert (await client.post(BASE + "/diagnosis", json=auth)).status_code == 404
    print("手机单独授权与原机凭据检查，转写零外发；模拟云诊断仅含预览的 4 个字段，解绑后拒查")


async def test_claim_concurrency_revoke_and_expiry(api, simulated, monkeypatch):
    client, _, pool = api
    _, source, _ = await login(api)
    entry, proceed = Event(), Event()
    calls = []

    def slow(*_):
        calls.append(1)
        entry.set()
        proceed.wait(8)
        return [{"start": 0, "end": 1, "text": "中途撤销"}]

    monkeypatch.setattr(providers, "recognize", slow)
    body = plan(source)
    job = await create(client, body)
    call = asyncio.create_task(client.post(upload(job, body), content=sample()))
    try:
        assert await asyncio.to_thread(entry.wait, 4)
        second = await client.post(upload(job, body), content=sample())
        assert second.json()["status"] == "running"
        await client.post(job + "/action", json={"action": "revoke_audio"})
    finally:
        proceed.set()
        await call
    result = (await client.get(job)).json()
    assert calls == [1] and not result["items"][0]["lines"] and result["alerts"] == []
    with pool.connection() as db:
        db.execute("UPDATE analysis_jobs SET expires_at=now()-interval '1 second' WHERE id=%s", (result["id"],))
    assert (await client.post(job + "/action", json={"action": "resume"})).status_code == 403


async def test_inflight_summary_erase_and_duplicate_grant(api, simulated, monkeypatch):
    client, _, pool = api
    owner, source, user = await login(api)
    body = plan(source)
    job = await create(client, body)
    entered, speech_done, summarizing, proceed = Event(), Event(), Event(), Event()
    calls = []

    def speech(*_):
        calls.append("speech")
        entered.set()
        speech_done.wait(8)
        return [{"start": 0, "end": 1, "text": "请帮忙"}]

    def summary(*_):
        calls.append("summary")
        summarizing.set()
        proceed.wait(8)
        return "不应再次写回本段"

    monkeypatch.setattr(providers, "recognize", speech)
    monkeypatch.setattr(providers, "generate", summary)
    call = asyncio.create_task(client.post(upload(job, body), content=sample()))
    try:
        assert await asyncio.to_thread(entered.wait, 4)
        again = await create(client, {**body, "watch": ["请帮忙"], "notify": False})
        speech_done.set()
        assert await asyncio.to_thread(summarizing.wait, 4)
        snapshot = (await client.get(again)).json()
        assert len(snapshot["alerts"]) == 1 and snapshot["alerts"][0]["notified_at"] is None
        assert snapshot["alerts"][0]["word"] == "请帮忙"
        assert (await client.get(job)).json()["alerts"][0]["word"] == "帮忙"
        target = job + "/erase/" + body["items"][0]["clip_id"]
        assert (await client.post(target, json={"current_password": user["password"]})).status_code == 204
    finally:
        speech_done.set()
        proceed.set()
        await call
    assert calls == ["speech", "summary"]
    for url in (job, again):
        row = (await client.get(url)).json()
        assert not row["alerts"] and not row["periods"][0]["summary"]
    with pool.connection() as db:
        assert not db.execute("""SELECT 1 FROM analysis_tasks WHERE account_id=%s
                              AND (state<>'deleted' OR result IS NOT NULL)""", (owner,)).fetchone()
    print("并行授权复用同一转写但各查自己的关注词，删除后在途摘要不能写回")

async def test_completed_work_survives_key_rotation(api, simulated):
    client = api[0]
    _, source, _ = await login(api)
    first, _ = await key(client)
    plan1 = plan(source, speech="openai", speech_model="gpt-transcribe", speech_key=first,
                 cloud_audio_granted=True, writer="openai", writer_model="example",
                 writer_key=first, text_granted=True)
    original = await create(client, plan1)
    assert (await client.post(upload(original, plan1), content=sample())).status_code == 202
    before = (await client.get(original)).json()
    assert before["items"][0]["status"] == before["periods"][0]["status"] == "done"
    second, _ = await key(client, old=first)
    assert (await client.post(upload(original, plan1), content=sample())).status_code == 403
    after = (await client.get(await create(client, {**plan1, "speech_key": second, "writer_key": second}))).json()
    assert after["items"][0]["status"] == after["periods"][0]["status"] == "done"
    for field in ("items", "periods"):
        assert after[field][0]["request_id"] == before[field][0]["request_id"]
    assert after["alerts"] == before["alerts"]
    assert len([r for r in simulated if r.method == "POST"]) == 2
    print("已完成片段换凭据重新授权，模拟云转写、周期文本及预警均仅一次")
