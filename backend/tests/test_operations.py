"""受控时钟、声音事件与控制权限。只用隔离账号和合成报告。"""
from datetime import datetime
from uuid import uuid4

import pytest

from app.health import tick
from identity_helpers import registered, sign_in
from test_devices import DEVICES, pair, report


@pytest.mark.anyio
async def test_history_lost_alerts_and_isolation(api):
    client, _, pool = api
    who, _ = await registered(api)
    phone, viewer = await sign_in(api, who), await sign_in(api, who)
    other = await sign_in(api, (await registered(api))[0])
    device = await pair(client, phone)
    base = DEVICES + "/" + device["device_id"]
    packet = report(device, silence=True, writing="storage_full", transmission="interrupted")
    assert (await client.post(base+"/reports", headers=phone, json=packet)).status_code == 200
    with pool.connection() as db:
        db.execute("UPDATE device_status SET received_at=now()-interval '48 seconds' WHERE device_id=%s",
                   (device["device_id"],))
        db.execute("UPDATE health_reports SET received_at=now()-interval '48 seconds' WHERE device_id=%s",
                   (device["device_id"],))
    tick(pool)
    tick(pool)
    status = (await client.get(base+"/status", headers=viewer)).json()
    assert status["current"]["capture"] == "unknown" and status["last_snapshot"]["silence"]
    question = {"question": "帮我开启麦克风"}
    answer = (await client.post(base+"/diagnosis", headers=viewer, json=question)).json()
    assert answer["current"] is None
    assert datetime.fromisoformat(answer["facts"][0]["at"]) == datetime.fromisoformat(status["last_report_at"])
    assert "原操作入口" in answer["next"][0] and "未知" in answer["unknown"][0]
    assert (await client.get(base+"/activity", headers=viewer)).json()["commands"] == []
    assert (await client.post(base+"/diagnosis", headers=other, json=question)).status_code == 404
    assert (await client.get(base+"/activity", headers=other)).status_code == 404
    assert (await client.post(base+"/reports", headers=phone, json=report(device, 2))).status_code == 200
    sounds = [{"id": str(uuid4()), "kind": k, "at": packet["observed_at"], "confidence": .8}
              for k in ("loud", "impact", "noise", "glass")]
    batch = {"events": sounds, "device_key": device["device_key"], "role_version": 0}
    assert (await client.post(base+"/events", headers=viewer, json=batch)).status_code == 404
    for _ in range(2):
        assert (await client.post(base+"/events", headers=phone, json=batch)).status_code == 200
    path = base + "/events/"+sounds[0]["id"]+"/false-alarm"
    assert (await client.post(path, headers=other, json={"confirm": True})).status_code == 404
    assert (await client.post(path, headers=viewer, json={"confirm": True})).status_code == 200
    data = (await client.get(base+"/activity", headers=viewer)).json()
    assert len(data["reports"]) == 2 and len(data["events"]) == 8
    assert sum(e["false_alarm"] for e in data["events"]) == 1
    assert {e["kind"] for e in data["events"]} >= {"lost", "reconnected", "storage_full", "transfer_interrupted"}
    assert device["device_key"] not in str(data)
    print("重复失联去重，多故障、四类声音重传和误报归属通过")


@pytest.mark.anyio
async def test_command_lifetime_and_receipts(api):
    c, _, pool = api
    who, _ = await registered(api)
    phone, controller = await sign_in(api, who), await sign_in(api, who)
    ctl = await pair(c, controller, role="controller")
    device = await pair(c, phone)
    base = DEVICES + "/" + device["device_id"]
    session = str(uuid4())

    async def send(kind, **options):
        return await c.post(base+"/commands", headers=controller, json={
            "kind": kind, "confirm": True, "controller_key": ctl["device_key"], **options})

    async def update(seq, **kwargs):
        r = await c.post(base+"/reports", headers=phone, json=report(device, seq, **kwargs))
        assert r.status_code == 200
        return r.json()["commands"]

    async def ack(item, state, author=phone):
        return await c.post(base+"/commands/"+item["id"]+"/receipt", headers=author, json={
            "device_key": device["device_key"], "session": item["session"], "role_version": 0, "state": state})

    assert (await send("resume")).status_code == 409
    assert (await send("query")).status_code == 200
    queued = await update(1, session=session)
    assert len(queued) == 1 and queued[0]["kind"] == "query"
    assert (await ack(queued[0], "failed")).json()["state"] == "failed"
    assert (await send("lock")).status_code == 409
    assert (await send("stop")).status_code == 401
    assert (await send("stop", confirm=False, current_password=who["password"])).status_code == 422
    target = (await send("stop", current_password=who["password"])).json()
    assert (await send("stop", current_password=who["password"])).status_code == 409
    assert (await ack(target, "running")).status_code == 409
    assert (await ack(target, "received", controller)).status_code == 404
    for step in ("received", "running", "success"):
        assert (await ack(target, step)).json()["state"] == step
    assert (await ack(target, "running")).status_code == 409
    await update(2, session=session, lock_allowed=True)
    lock = (await send("lock")).json()
    with pool.connection() as db:
        db.execute("UPDATE device_commands SET expires_at=now()-interval '1 second' WHERE id=%s", (lock["id"],))
    assert (await ack(lock, "received")).json()["state"] == "timeout"
    action = (await c.get(base+"/activity", headers=controller)).json()["commands"][0]
    assert action["receipts"][0]["late"] and action["state"] == "timeout"
    assert (await send("local_only")).status_code == 200
    assert not await update(3, session=str(uuid4()))
    assert (await c.get(base+"/activity", headers=controller)).json()["commands"][0]["state"] == "failed"
    assert (await send("local_only")).status_code == 200
    with pool.connection() as db:
        db.execute("""UPDATE auth_sessions SET revoked_at=now() WHERE token_hash=(
            SELECT actor FROM device_commands WHERE device_id=%s ORDER BY created_at DESC LIMIT 1)""",
                   (device["device_id"],))
    assert not await update(4, session=session)
    print("离线仅查询、停机验证、顺序、过期迟到、换会话与撤权通过")


@pytest.mark.anyio
async def test_guarded_unbind(api):
    c, _, _ = api
    who, _ = await registered(api)
    phone, other = await sign_in(api, who), await sign_in(api, who)
    for local in (True, False):
        device = await pair(c, phone)
        base = DEVICES + "/" + device["device_id"]
        assert (await c.post(base+"/reports", headers=phone, json=report(device, protected=True))).status_code == 200
        assert (await c.post(base+"/unbind", headers=other, json={"confirm": True})).status_code == 401
        proof = {"device_key": device["device_key"]} if local else {"current_password": who["password"]}
        assert (await c.post(base+"/unbind", headers=phone if local else other,
                             json={"confirm": True, **proof})).status_code == 204

@pytest.mark.anyio
async def test_stop_result_after_next_heartbeat(api):
    """原机已按许可停止，首次成功回执遇到断网。先同步事实，再补交原结果。"""
    c, _, _ = api
    who, _ = await registered(api)
    phone, viewer = await sign_in(api, who), await sign_in(api, who)
    device = await pair(c, phone)
    base = DEVICES + "/" + device["device_id"]
    session = str(uuid4())
    assert (await c.post(base+"/reports", headers=phone, json=report(device, session=session))).status_code == 200
    command = (await c.post(base+"/commands", headers=viewer, json={
        "controller_key": (await pair(c, viewer, role="controller"))["device_key"],
        "confirm": True, "kind": "stop", "current_password": who["password"]})).json()
    path = base+"/commands/"+command["id"]+"/receipt"
    proof = {"role_version": 0, "session": session, "device_key": device["device_key"]}
    for stage in ("received", "running"):
        assert (await c.post(path, headers=phone, json={**proof, "state": stage})).json()["state"] == stage
    ended = report(device, 2, session=None, capture="stopped", writing="stopped")
    assert not (await c.post(base+"/reports", headers=phone, json=ended)).json()["commands"]
    final = await c.post(path, headers=phone, json={**proof, "state": "success"})
    assert final.json()["state"] == "success"
    assert (await c.post(path, headers=phone, json={**proof, "state": "success"})).status_code == 409
    record = (await c.get(base+"/activity", headers=viewer)).json()["commands"][0]
    assert record["state"] == "success" and len(record["receipts"]) == 3
    print("先到停止快照，后补原会话回执，不重复执行，终态一致")

@pytest.mark.anyio
async def test_controller_role_and_binding_at_delivery(api):
    c, _, _ = api
    who, _ = await registered(api)
    phone, viewer = await sign_in(api, who), await sign_in(api, who)
    device = await pair(c, phone)
    base = DEVICES + "/" + device["device_id"]
    command = {"kind": "query", "confirm": True}

    async def send():
        return await c.post(base+"/commands", headers=viewer, json=command)

    assert (await send()).status_code == 403
    ctl = await pair(c, viewer, role="controller")
    ctl_base = DEVICES + "/" + ctl["device_id"]
    command["controller_key"] = device["device_key"]
    assert (await send()).status_code == 403
    command["controller_key"] = ctl["device_key"]
    assert (await send()).status_code == 200
    proof = {"device_key": ctl["device_key"], "confirm": True}
    for revision, role in enumerate(("monitor", "controller")):
        assert (await c.post(ctl_base+"/role", headers=viewer, json={**proof,
            "role_version": revision, "role": role})).status_code == 200
        if role == "monitor":
            assert (await send()).status_code == 403
    assert (await c.post(base+"/reports", headers=phone, json=report(device))).json()["commands"] == []
    queued = (await send()).json()
    ack = {"device_key": device["device_key"], "role_version": 0, "session": None}
    path = base+"/commands/"+queued["id"]+"/receipt"
    assert (await c.post(path, headers=phone, json={**ack, "state": "received"})).json()["state"] == "received"
    assert (await c.post(ctl_base+"/unbind", headers=viewer, json=proof)).status_code == 204
    assert (await c.post(path, headers=phone, json={**ack, "state": "running"})).json()["state"] == "failed"
    assert (await send()).status_code == 403
    print("主控须有绑定与证明，角色往返不复活旧命令，解绑不发放执行许可")
