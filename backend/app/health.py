"""设备时间线和主动通知。服务端接收时间与设备观测时间分别保存。"""
import asyncio
import os
from contextlib import suppress
from datetime import timedelta
from typing import Literal
from uuid import UUID

import psycopg
from fastapi import APIRouter, Request, WebSocket, WebSocketDisconnect
from fastapi.encoders import jsonable_encoder
from psycopg.types.json import Jsonb
from psycopg_pool import PoolTimeout, TooManyRequests
from pydantic import AwareDatetime, Field

from .auth.schemas import Confirm, Input
from .auth.security import Rejected, current, event, rate_limit, session_credentials
from .devices.schemas import DeviceProof

router = APIRouter()
TIMEOUT = timedelta(seconds=max(15, min(600, int(os.getenv("ROOMGUARD_LOST_SECONDS", "45")))))


def owned(db, user, device):
    row = db.execute("""SELECT d.role, d.name, d.role_version, s.received_at, s.observed_at,
                        s.sequence, s.snapshot, statement_timestamp() AS checked_at
        FROM devices d LEFT JOIN device_status s ON d.id=s.device_id AND d.role_version=s.role_version
        WHERE d.id=%s AND d.account_id=%s AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL""",
                     (device, user["id"])).fetchone()
    if not row:
        raise Rejected(404, "device_not_found", "找不到可访问的配对设备")
    return row


def lost(db, device=None):
    db.execute("""INSERT INTO health_events(device_id, kind, at, episode)
        SELECT s.device_id, 'lost', s.received_at + %s, s.sequence
        FROM device_status s JOIN devices d ON d.id=s.device_id AND d.role_version=s.role_version
        WHERE d.revoked_at IS NULL AND d.role='monitor' AND s.received_at<=clock_timestamp()-%s
        AND (%s::uuid IS NULL OR s.device_id=%s)
        AND NOT EXISTS (SELECT 1 FROM health_events e WHERE e.device_id=s.device_id
            AND e.kind='lost' AND e.episode=s.sequence)
        ON CONFLICT DO NOTHING""", (TIMEOUT, TIMEOUT, device, device))


def tick(pool):
    with pool.connection() as db:
        lost(db)
        db.execute("""UPDATE device_commands SET state='timeout', reason='expired', changed_at=clock_timestamp()
            WHERE state IN ('sent','received','running') AND expires_at<=clock_timestamp()""")


async def watch(pool, exchanges):
    while True:
        exchanges.expire()
        try:
            await asyncio.to_thread(tick, pool)
        except (psycopg.Error, PoolTimeout, TooManyRequests):
            # 存储故障时不补造离线报告。恢复后仍依最后一条实际心跳计时。
            await asyncio.sleep(3)
        await asyncio.sleep(2)


def record(db, device, body, receipt):
    old = db.execute("""SELECT snapshot,received_at FROM health_reports
                       WHERE device_id=%s AND role_version=%s ORDER BY sequence DESC LIMIT 1""",
                     (device, body.role_version)).fetchone()
    db.execute("""INSERT INTO health_reports VALUES (%s,%s,%s,%s,%s,%s)""",
               (device, body.sequence, body.role_version, receipt["received_at"], body.observed_at,
                Jsonb(body.snapshot.model_dump(mode="json"))))
    snap = body.snapshot
    if old and receipt["received_at"] - old["received_at"] >= TIMEOUT:
        db.execute("INSERT INTO health_events(device_id,kind,at,episode) VALUES (%s,'reconnected',%s,%s)",
                   (device, receipt["received_at"], body.sequence))
    for field, values in (
        ("capture", {"interrupted": "capture_interrupted", "permission_required": "permission_required"}),
        ("writing", {"failed": "write_failed", "storage_full": "storage_full"}),
        ("sound_alert", {"failed": "alert_failed"}), ("transmission", {"interrupted": "transfer_interrupted"}),
    ):
        value = getattr(snap, field)
        if value in values and (not old or old["snapshot"].get(field) != value):
            db.execute("INSERT INTO health_events(device_id,kind,at,episode) VALUES (%s,%s,%s,%s)",
                       (device, values[value], body.observed_at, body.sequence))


class Sound(Input):
    id: UUID
    kind: Literal["loud", "impact", "glass", "noise"]
    at: AwareDatetime
    confidence: float = Field(ge=0, le=1, strict=True)


class Sounds(DeviceProof):
    role_version: int = Field(ge=0, strict=True)
    events: list[Sound] = Field(min_length=1, max_length=50)


@router.post("/api/v1/devices/{device_id}/events")
def receive_sounds(device_id: UUID, body: Sounds, request: Request):
    from .devices.routes import mobile_user, verified_device
    with request.app.state.pool.connection() as db:
        device = verified_device(db, mobile_user(db, request), device_id, body)
        if device["role"] != "monitor" or device["role_version"] != body.role_version:
            raise Rejected(409, "role_changed", "请在本机核对角色")
        for entry in body.events:
            db.execute("""INSERT INTO health_events(id,device_id,kind,at,confidence)
                VALUES (%s,%s,%s,%s,%s) ON CONFLICT DO NOTHING""",
                       (entry.id, device_id, entry.kind, entry.at, entry.confidence))
        return {"accepted": [e.id for e in body.events]}


@router.post("/api/v1/devices/{device_id}/events/{event_id}/false-alarm")
def false_alarm(device_id: UUID, event_id: UUID, body: Confirm, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        owned(db, user, device_id)
        if not db.execute("""UPDATE health_events SET false_alarm=true
            WHERE id=%s AND device_id=%s AND confidence IS NOT NULL""", (event_id, device_id)).rowcount:
            raise Rejected(404, "event_missing", "未找到可标记的声音事件")
        event(db, "false_alarm", user["id"])
        return {"id": event_id, "false_alarm": True}


class Playback(Input):
    stream: UUID
    state: Literal["waiting", "playing", "interrupted", "ended"]
    at: AwareDatetime
    received_at: AwareDatetime | None = None
    processed_at: AwareDatetime | None = None
    silence: bool = False


@router.post("/api/v1/devices/{device_id}/playback")
def playback(device_id: UUID, body: Playback, request: Request):
    _, key = session_credentials(request)
    rate_limit(request, "player", key, 360, 3600)
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        source = owned(db, user, device_id)
        if (abs(source["checked_at"] - body.at) > TIMEOUT or
                any(v and v > body.at for v in (body.received_at, body.processed_at)) or
                (body.state == "playing" and (not body.received_at or not body.processed_at))):
            raise Rejected(422, "invalid_time", "播放证据不足或时间异常")
        # 只接受本会话握手过的音源，允许断线后补交最后的中断状态。
        match = db.execute("""SELECT 1 FROM playback_bindings WHERE stream=%s AND device_id=%s
                              AND viewer=%s""", (body.stream, device_id, key)).fetchone()
        if not match:
            raise Rejected(403, "stream_mismatch", "当前会话未连接该音源")
        db.execute("""INSERT INTO playback_reports(device_id,controller,stream,state,at,received_at,processed_at,silence)
            VALUES (%s,%s,%s,%s,%s,%s,%s,%s)""", (device_id, user["device_id"], body.stream, body.state,
                                               body.at, body.received_at, body.processed_at, body.silence))
        return {"state": body.state}


def timeline(db, user, device_id, since=None, until=None):
    reports = db.execute("""SELECT sequence,received_at,observed_at,snapshot FROM health_reports
        WHERE device_id=%s AND (%s::timestamptz IS NULL OR received_at>=%s)
          AND (%s::timestamptz IS NULL OR received_at<%s)
        ORDER BY sequence DESC LIMIT 120""", (device_id, since, since, until, until)).fetchall()
    events = db.execute("""SELECT id,kind,at,confidence,false_alarm,episode,seen_at FROM health_events
        WHERE device_id=%s AND (%s::timestamptz IS NULL OR at>=%s)
          AND (%s::timestamptz IS NULL OR at<%s) ORDER BY at DESC LIMIT 120""",
                        (device_id, since, since, until, until)).fetchall()
    player = db.execute("""SELECT id,stream,state,at,received_at,processed_at,silence,recorded_at
        FROM playback_reports WHERE device_id=%s AND controller=%s
        ORDER BY at DESC,id DESC LIMIT 20""", (device_id, user["device_id"])).fetchall()
    actions = db.execute("""SELECT c.id,c.kind,c.session,c.created_at,c.expires_at,c.state,c.reason,c.changed_at,
        COALESCE((SELECT jsonb_agg(jsonb_build_object('state',r.state,'at',r.at,'reason',r.reason,'late',r.late)
          ORDER BY at) FROM command_receipts r WHERE r.command_id=c.id),'[]') AS receipts
        FROM device_commands c WHERE c.device_id=%s ORDER BY created_at DESC LIMIT 30""", (device_id,)).fetchall()
    return {"reports": reports, "events": events, "commands": actions, "playback": player}


@router.get("/api/v1/devices/{device_id}/activity")
def activity(device_id: UUID, request: Request, since: AwareDatetime | None = None, until: AwareDatetime | None = None):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        owned(db, user, device_id)
        return timeline(db, user, device_id, since, until)


def updates(ws, after):
    with ws.app.state.pool.connection() as db:
        user = current(db, ws)
        if user["client"] != "web":
            raise Rejected(403, "web_required", "请从主控访问")
        if after is None:
            return db.execute("SELECT COALESCE(max(serial),0) AS n FROM health_events").fetchone()["n"], str(user["id"])
        rows = db.execute("""SELECT e.id,e.serial,e.kind,e.at,d.id AS device_id,d.name,e.episode,
             h.received_at AS last_report_at,h.snapshot AS last_snapshot
             FROM health_events e JOIN devices d ON e.device_id=d.id
             LEFT JOIN health_reports h ON h.device_id=e.device_id AND h.sequence=e.episode
             WHERE d.account_id=%s AND d.revoked_at IS NULL AND e.serial>%s ORDER BY e.serial LIMIT 50""",
                          (user["id"], after)).fetchall()
        return rows[-1]["serial"] if rows else after, rows


@router.websocket("/ws/v1/state")
async def state(ws: WebSocket):
    if ws.url.query or ws.headers.get("origin") != ws.app.state.settings.origin:
        await ws.close(4403)
        return
    await ws.accept()
    try:
        after, owner = await asyncio.to_thread(updates, ws, None)
        await ws.send_json({"type": "ready", "version": 1, "account_id": owner})
        while True:
            try:
                if (await asyncio.wait_for(ws.receive(), timeout=1))["type"] == "websocket.disconnect":
                    return
                await ws.close(4400)
                return
            except TimeoutError:
                after, rows = await asyncio.to_thread(updates, ws, after)
                for row in rows:
                    await ws.send_json(jsonable_encoder({"type": "event", "version": 1, **row}))
    except Rejected:
        close_code = 4401
    except (WebSocketDisconnect, OSError):
        return
    except (psycopg.Error, PoolTimeout, TooManyRequests):
        close_code = 1013
    # 退出时页面可能已先关闭连接，此时无需再向已离线的客户端发送关闭帧。
    with suppress(WebSocketDisconnect, OSError):
        await ws.close(close_code)

class Question(Input):
    question: str = Field(min_length=1, max_length=300, repr=False)
    since: AwareDatetime | None = None
    until: AwareDatetime | None = None


@router.post("/api/v1/devices/{device_id}/diagnosis")
def diagnose(device_id: UUID, body: Question, request: Request):
    """只读整理已有证据。任何问句都不能触发命令、录音或材料外发。"""
    if body.since and body.until and body.since >= body.until:
        raise Rejected(422, "invalid_range", "请核对起止时间")
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        row = owned(db, user, device_id)
        history = timeline(db, user, device_id, body.since, body.until)
    facts, unknown, steps = [], [], []
    evidence = row["snapshot"]
    checked = row["checked_at"]
    fresh = (evidence and checked-row["received_at"] < TIMEOUT
             and abs(checked-row["observed_at"]) < TIMEOUT)
    if evidence:
        facts.append({"source": "device", "at": row["received_at"], "ref": str(row["sequence"]),
                      "capture": evidence["capture"], "writing": evidence["writing"],
                      "reliable": evidence["last_reliable_write_at"], "transmission": evidence["transmission"]})
    if not fresh:
        unknown.append("当前采集、写入和传输未知。未收到足够新的设备证据。")
        steps.append("核对手机供电、网络、系统时间及前台通知，回到原机检查权限。")
    elif evidence["writing"] in ("storage_full", "failed"):
        steps.append("在原机核对可用空间和最后可回放的片段。")
    if history["playback"]:
        play = history["playback"][0]
        facts.append({"source": "player", "ref": str(play["id"]), **play})
        if play["state"] != "playing" or abs(checked-play["at"]) >= TIMEOUT:
            unknown.append("当前没有足够证据确认本主控正在播放。")
            steps.append("核对接收与播放处理时间，检查私网连接、浏览器静音和电脑输出。")
        elif play["silence"]:
            steps.append("主控最后处理的是有效静音帧，检查现场声源和输入音量。")
    else:
        unknown.append("本主控没有播放报告，无法确认是否收到声音。")
        steps.append("确认原机允许本次传输，再在本页连接收听。")
    if history["commands"]:
        last = history["commands"][0]
        facts.append({"source": "command", "ref": str(last["id"]), "kind": last["kind"],
                      "at": last["changed_at"], "state": last["state"], "reason": last["reason"]})
    for entry in history["events"][:12]:
        facts.append({"source": "event", "at": entry["at"], "kind": entry["kind"],
                      "ref": str(entry["id"]), "false_alarm": entry["false_alarm"]})
    if any(word in body.question for word in ("打开", "开启", "麦克风", "开麦", "启用", "停止", "删除")):
        steps.insert(0, "诊断只能查阅记录。开麦须由持机人在监测手机授权并主动开启，停止或删除请使用原操作入口。")
    if not steps:
        steps.append("在本页核对输出设备并回听实际保存的片段。")
    return {"device_id": device_id, "name": row["name"], "checked_at": checked, "facts": facts,
            "unknown": unknown, "next": steps, "current": evidence if fresh else None}
