"""个人模型、片段分析和单独授权的只读事件解读。"""

import hashlib
import struct
from datetime import UTC, datetime
from threading import BoundedSemaphore
from uuid import UUID, uuid4

from fastapi import APIRouter, BackgroundTasks, Request
from starlette.concurrency import run_in_threadpool

from ..auth.security import Rejected, current, event, rate_limit, session_credentials
from ..devices.routes import verified_device
from ..devices.schemas import DeviceProof
from . import engine, keys, providers, vault
from .schemas import Action, Diagnosis, Erase, Phone, Plan, Range

router = APIRouter(prefix="/api/v1/analysis", tags=["个人模型与分析"])
router.include_router(keys.router)
# 原音仅保留在有界内存中。新工作遇到满额时由用户稍后恢复。
slots = BoundedSemaphore(2)


def grant(db, user, plan, *, phone=False):
    owner = user["id"]
    plan_id = uuid4()
    diagnosis = isinstance(plan, Diagnosis)
    kind = "diagnosis" if diagnosis else "phone" if phone else plan.kind
    if kind == "self" and (user["client"] != "web" or user["device_id"] != plan.source):
        raise Rejected(403, "wrong_source", "只可提交当前浏览器的本机录音")
    role = None if kind == "self" else engine.paired(db, owner, plan.source)
    if not diagnosis:
        if not plan.windows_granted or plan.cloud_audio_granted != (plan.speech == "openai"):
            raise Rejected(403, "private_required", "请分别核对本人 Windows 转写与云音频授权")
        if plan.speech == "local" and plan.speech_model != providers.local_model():
            raise Rejected(409, "local_unavailable", "请配置本机 speech 依赖和本地权重后刷新")
        if plan.speech == "openai" and plan.speech_model not in ("gpt-transcribe", "whisper-1"):
            raise Rejected(422, "speech_model", "未接入该转写模型")
        keys.credential(db, owner, plan.speech, plan.speech_key)
    if (plan.writer == "local" and plan.writer_model != "extract-v1") or (
            plan.writer == "gemini" and ":" in plan.writer_model):
        raise Rejected(422, "writer_model", "请检查文本模型 ID")
    if (plan.text_granted != (plan.writer in providers.HOSTS)
            or (diagnosis and not plan.text_granted)):
        raise Rejected(403, "text_required", "请单独授权该次云文本或云诊断")
    keys.credential(db, owner, plan.writer, plan.writer_key)
    if plan.end_ms > datetime.now(UTC).timestamp() * 1000 + 1000:
        raise Rejected(422, "future", "只能分析已封存的时段，请核对设备时钟")
    engine.expire_leases(db, owner)
    watch = [] if diagnosis else list(dict.fromkeys(x.strip() for x in plan.watch))
    row = db.execute("""INSERT INTO analysis_jobs(id,account_id,source,kind,role_version,start_ms,end_ms,
                     period_minutes,watch,notify,speech,speech_model,speech_key,writer,writer_model,
                     writer_key,expires_at) VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,
                     clock_timestamp()+%s*interval '1 minute') RETURNING *""",
                     (plan_id, owner, plan.source, kind, role, plan.start_ms, plan.end_ms,
                      1440 if diagnosis else plan.period_minutes, vault.seal(owner, f"watch:{plan_id}", watch),
                      False if diagnosis else plan.notify, "" if diagnosis else plan.speech,
                      "" if diagnosis else plan.speech_model, None if diagnosis else plan.speech_key,
                      plan.writer, plan.writer_model, plan.writer_key, plan.expires_minutes)).fetchone()
    event(db, "analysis_" + kind + "_granted", owner)
    if not diagnosis:
        for item in plan.items:
            scope = engine.digest(plan.source, item.clip_id, item.start_ms, item.sha256)
            unit = engine.task(db, owner, "audio", scope, item.samples,
                               plan.speech, plan.speech_model, plan.speech_key)
            db.execute("""INSERT INTO analysis_items(account_id,job_id,clip_id,start_ms,samples,sha256,task_id)
                       VALUES (%s,%s,%s,%s,%s,%s,%s)""", (owner, plan_id, item.clip_id, item.start_ms,
                       item.samples, item.sha256, unit["id"]))
            if unit["state"] == "done":
                lines = vault.open_sealed(owner, f"result:{unit['id']}", unit["result"])
                engine.hit(db, row, {**item.model_dump(), "task_id": unit["id"]}, lines)
    return row


def receipt(job):
    return {"id": job["id"], "expires_at": job["expires_at"]}


@router.post("/jobs", status_code=201)
def create(body: Plan, request: Request, background: BackgroundTasks):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        if user["client"] != "web":
            raise Rejected(403, "browser_required", "请在所选录音所在的主控浏览器授权")
        job = grant(db, user, body)
    background.add_task(engine.summarize, request, job["id"])
    return receipt(job)


@router.post("/phone/{device_id}", status_code=201)
def phone(device_id: UUID, body: Phone, request: Request, background: BackgroundTasks):
    if not body.granted:
        raise Rejected(403, "grant_required", "本段尚未授权交本人 Windows 本机转写")
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        if user["client"] != "mobile":
            raise Rejected(403, "mobile_required", "请在手机本机确认")
        verified_device(db, user, device_id, body)
        plan = Plan(source=device_id, kind="remote", start_ms=body.start_ms, end_ms=body.end_ms,
                    items=[body.model_dump(exclude={"device_key", "granted"})], notify=False, watch=[],
                    period_minutes=15, speech="local", speech_model=providers.local_model() or "unavailable",
                    windows_granted=True, cloud_audio_granted=False, text_granted=False,
                    writer="local", writer_model="extract-v1", expires_minutes=30)
        job = grant(db, user, plan, phone=True)
    background.add_task(engine.summarize, request, job["id"])
    return receipt(job)


def check_upload(request, job_id, clip_id, submit=False):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        job = engine.access(db, user, job_id)
        if job["kind"] == "phone":
            proof = request.headers.get("x-roomguard-device-key", "")
            if user["client"] != "mobile" or len(proof) != 43:
                raise Rejected(403, "phone_required", "需要原手机的配对凭据")
            verified_device(db, user, job["source"], DeviceProof(device_key=proof))
        elif user["client"] != "web" or (job["kind"] == "self" and user["device_id"] != job["source"]):
            raise Rejected(403, "wrong_source", "请使用原浏览器提交")
        engine.authorize(db, job, True)
        engine.expire_leases(db, user["id"])
        row = db.execute("""SELECT i.*, t.* FROM analysis_items i JOIN analysis_tasks t ON i.task_id=t.id
                          WHERE i.job_id=%s AND i.clip_id=%s AND i.account_id=%s""",
                         (job_id, clip_id, user["id"])).fetchone()
        if not row:
            raise Rejected(404, "not_granted", "片段不在授权范围")
        unit = engine.claim(db, job, row) if submit else None
        return row, unit


def valid_wave(data, item):
    size = item["samples"] * 2
    header = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", size + 36, b"WAVE", b"fmt ", 16, 1, 1,
                         16000, 32000, 2, 16, b"data", size)
    return (len(data) == size + 44 and data[:44] == header
            and hashlib.sha256(data).hexdigest() == item["sha256"])


def process_audio(*args):
    try:
        engine.execute(*args)
    finally:
        slots.release()


@router.post("/jobs/{job_id}/audio/{clip_id}", status_code=202)
async def audio(job_id: UUID, clip_id: UUID, request: Request, background: BackgroundTasks):
    item, _ = await run_in_threadpool(check_upload, request, job_id, clip_id)
    if item["state"] != "ready":
        return {"id": job_id, "status": item["state"]}
    if not slots.acquire(blocking=False):
        raise Rejected(429, "busy", "本机分析正忙，请稍后继续")
    queued = False
    try:
        data = bytearray()
        expected = item["samples"] * 2 + 44
        async for chunk in request.stream():
            if len(data) + len(chunk) > expected:
                raise Rejected(413, "audio_size", "音频超过本段授权大小")
            data.extend(chunk)
        if not valid_wave(data, item):
            raise Rejected(422, "changed", "音频内容或格式不符，请重新核对原片段")
        item, unit = await run_in_threadpool(check_upload, request, job_id, clip_id, True)
        if unit:
            background.add_task(process_audio, request, job_id, unit, bytes(data), item)
            queued = True
        return {"id": job_id, "status": "running" if unit else item["state"]}
    finally:
        if not queued:
            slots.release()


@router.post("/diagnosis/preview")
def preview(body: Range, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        engine.paired(db, user["id"], body.source)
        rows = engine.metadata(db, body.model_dump())
        return {"events": rows, "digest": engine.digest(body.model_dump(), rows)}


@router.post("/diagnosis", status_code=201)
def diagnose(body: Diagnosis, request: Request, background: BackgroundTasks):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        job = grant(db, user, body)
        rows = engine.metadata(db, job)
        scope = {key: job[key] for key in ("source", "start_ms", "end_ms")}
        if not rows or body.digest != engine.digest(scope, rows):
            raise Rejected(409, "changed", "无事件或预览资料已变化，请重新核对")
        unit = engine.task(db, user["id"], "diagnosis", engine.digest(scope), body.digest,
                           body.writer, body.writer_model, body.writer_key)
        engine.link_period(db, job, body.start_ms, body.end_ms, unit)
        if unit["state"] == "failed":
            db.execute("UPDATE analysis_tasks SET state='ready' WHERE id=%s", (unit["id"],))
            unit["state"] = "ready"
        unit = engine.claim(db, job, unit)
    if unit:
        background.add_task(engine.execute, request, job["id"], unit, rows)
    return receipt(job)


@router.get("/jobs")
def history(request: Request, after: UUID | None = None):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        rows = db.execute("""SELECT j.id,j.kind,j.source,j.start_ms,j.end_ms,j.created_at,j.paused,j.expires_at,
                          (SELECT count(*) FROM analysis_job_hits h WHERE h.job_id=j.id) AS hits
                          FROM analysis_jobs j LEFT JOIN devices d ON d.id=j.source AND d.account_id=j.account_id
                          AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL AND d.role_version=j.role_version
                          WHERE j.account_id=%s AND (j.kind='self' OR d.id IS NOT NULL)
                          AND (%s::uuid IS NULL OR (j.created_at,j.id)<(SELECT created_at,id FROM analysis_jobs
                          WHERE id=%s AND account_id=%s)) ORDER BY j.created_at DESC,j.id DESC LIMIT 31""",
                          (user["id"], after, after, user["id"])).fetchall()
    return {"items": rows[:30], "next": rows[29]["id"] if len(rows) > 30 else None}


@router.get("/notice")
def notice(request: Request):
    with request.app.state.pool.connection() as db:
        owner = current(db, request)["id"]
        return db.execute("""SELECT max(h.notified_at) AS notified_at FROM analysis_hits h
                          JOIN analysis_job_hits a USING(account_id,fingerprint)
                          JOIN analysis_jobs j ON j.id=a.job_id AND j.account_id=h.account_id
                          LEFT JOIN devices d ON d.id=j.source AND d.account_id=j.account_id
                          AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL AND d.role_version=j.role_version
                          WHERE h.account_id=%s AND j.notify AND (j.kind='self' OR d.id IS NOT NULL)""",
                          (owner,)).fetchone()


def public_task(row):
    return {"status": row["state"], "reason": row["reason"], "attempts": row["attempts"],
            "request_id": row["claim"], "started_at": row["started_at"], "finished_at": row["finished_at"]}


@router.get("/jobs/{job_id}")
def details(job_id: UUID, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        job = engine.access(db, user, job_id)
        engine.expire_leases(db, user["id"])
        watch = engine.watches(job)
        rows = engine.items(db, job)
        hits = db.execute("""SELECT h.* FROM analysis_hits h JOIN analysis_job_hits i
                          USING(account_id,fingerprint)
                          WHERE i.job_id=%s AND h.account_id=%s ORDER BY h.start_ms""",
                          (job_id, user["id"])).fetchall()
        alerts = []
        for hit in hits:
            word = vault.open_sealed(user["id"], "hit:" + hit["fingerprint"], hit["word"])
            alerts.append({"clip_id": hit["clip_id"], "word": word, "start_ms": hit["start_ms"],
                           "hit_at": hit["hit_at"], "notified_at": hit["notified_at"] if job["notify"] else None})
        by_start = {r["start_ms"]: r for r in db.execute("""SELECT p.*,t.state,t.reason,t.attempts,t.started_at,
                    t.finished_at,t.claim,t.result FROM analysis_periods p JOIN analysis_tasks t ON p.task_id=t.id
                    WHERE p.job_id=%s AND p.account_id=%s""", (job_id, user["id"]))}
        periods = []
        for start, stop in engine.periods(job):
            unit = by_start.get(start)
            period = {"start_ms": start, "end_ms": stop, "status": "waiting", "summary": None}
            if job["kind"] != "diagnosis":
                period.update(engine.coverage(rows, start, stop))
            if unit:
                period.update(public_task(unit), summary=engine.read_result(unit))
            periods.append(period)
        reasons = {}
        for audio in (True, False):
            try:
                engine.authorize(db, job, audio)
            except Rejected as e:
                reasons["audio" if audio else "text"] = e.message
        return {**{k: v for k, v in job.items() if k not in ("account_id", "watch", "speech_key", "writer_key")},
                "watch": watch, "blocked": reasons, "alerts": alerts, "periods": periods,
                "items": [{**public_task(r), "clip_id": r["clip_id"], "start_ms": r["start_ms"],
                           "samples": r["samples"], "sha256": r["sha256"], "lines": r["lines"]} for r in rows]}


@router.post("/jobs/{job_id}/action")
def change(job_id: UUID, body: Action, request: Request, background: BackgroundTasks):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        job = engine.access(db, user, job_id)
        action = body.action
        if action == "revoke_audio":
            db.execute("""UPDATE analysis_jobs SET audio_revoked_at=COALESCE(audio_revoked_at,clock_timestamp())
                        WHERE id=%s""", (job_id,))
        elif action == "revoke_text":
            db.execute("""UPDATE analysis_jobs SET text_revoked_at=COALESCE(text_revoked_at,clock_timestamp())
                        WHERE id=%s""", (job_id,))
        elif action == "pause":
            db.execute("UPDATE analysis_jobs SET paused=true WHERE id=%s", (job_id,))
        else:
            if job["kind"] == "diagnosis":
                raise Rejected(409, "preview_required", "请重新核对事件并授权本次只读解读")
            if action == "resume":
                engine.expire_leases(db, user["id"])
                job["paused"] = False
                audio_ok = text_ok = False
                for audio in (True, False):
                    try:
                        engine.authorize(db, job, audio)
                    except Rejected:
                        continue
                    if audio:
                        audio_ok = True
                    else:
                        text_ok = True
                if not (audio_ok or text_ok):
                    raise Rejected(403, "expired", "授权已失效，请重新核对后开启")
                db.execute("UPDATE analysis_jobs SET paused=false WHERE id=%s", (job_id,))
                db.execute("""UPDATE analysis_tasks SET state='ready',reason=NULL
                           WHERE account_id=%s AND state='failed' AND
                           ((%s AND id IN (SELECT task_id FROM analysis_items WHERE job_id=%s)) OR
                            (%s AND id IN (SELECT task_id FROM analysis_periods WHERE job_id=%s)))""",
                           (user["id"], audio_ok, job_id, text_ok, job_id))
            else:
                engine.authorize(db, job, False)
            background.add_task(engine.summarize, request, job_id, action == "summarize")
        event(db, "analysis_" + action, user["id"])
    return {"action": action}


@router.post("/jobs/{job_id}/erase/{clip_id}", status_code=204)
def erase(job_id: UUID, clip_id: UUID, body: Erase, request: Request):
    rate_limit(request, "analysis_delete", session_credentials(request)[1], 12, 90)
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        job = engine.access(db, user, job_id)
        keys.check_password(user, body)
        item = db.execute("""SELECT i.task_id,t.state FROM analysis_items i JOIN analysis_tasks t
                          ON t.id=i.task_id WHERE i.job_id=%s AND i.clip_id=%s
                          AND i.account_id=%s""", (job_id, clip_id, job["account_id"])).fetchone()
        if not item:
            raise Rejected(404, "not_found", "未找到该片段")
        if item["state"] not in ("done", "deleted"):
            raise Rejected(409, "not_finished", "本段尚未生成结果，请先暂停或撤销授权")
        task_id = item["task_id"]
        db.execute("""UPDATE analysis_tasks SET result=NULL,
                    state=CASE WHEN cloud AND state='running' THEN 'pending' ELSE 'deleted' END,
                    reason=CASE WHEN cloud AND state='running' THEN '源片段已删除，外部受理待核对' ELSE '已验证删除' END
                    WHERE account_id=%s AND state NOT IN ('pending','deleted') AND (id=%s OR id IN
                    (SELECT summary_id FROM analysis_summary_sources WHERE source_id=%s))""",
                   (user["id"], task_id, task_id))
        db.execute("DELETE FROM analysis_hits WHERE account_id=%s AND task_id=%s", (user["id"], task_id))
        event(db, "analysis_segment_erased", user["id"])
