"""串行领取同账号的工作，模型运行期间不占用账号锁或数据库连接。"""

import hashlib
import json
import re
from datetime import UTC, datetime
from uuid import uuid4

import psycopg

from ..auth.security import Rejected, current, event
from . import providers, vault
from .keys import credential


def digest(*values):
    return hashlib.sha256(json.dumps(values, sort_keys=True, default=str).encode()).hexdigest()


def end(item):
    return item["start_ms"] + (item["samples"] + 15) // 16


def paired(db, owner, source):
    device = db.execute("""SELECT role_version FROM devices WHERE account_id=%s AND id=%s
                         AND paired_at IS NOT NULL AND revoked_at IS NULL""", (owner, source)).fetchone()
    if not device:
        raise Rejected(404, "device_missing", "配对不可用")
    return device["role_version"]


def access(db, user, job_id):
    job = db.execute("SELECT * FROM analysis_jobs WHERE id=%s AND account_id=%s",
                     (job_id, user["id"])).fetchone()
    if not job or (job["kind"] != "self" and paired(db, user["id"], job["source"]) != job["role_version"]):
        raise Rejected(404, "job_missing", "找不到当前可访问的任务")
    return job


def authorize(db, job, audio):
    field = "speech" if audio else "writer"
    revoked = job["audio_revoked_at" if audio else "text_revoked_at"]
    if job["paused"] or revoked or job["expires_at"] <= datetime.now(UTC):
        raise Rejected(403, "grant_invalid", "已暂停、撤销或授权到期，请核对相关用途")
    if audio and job["kind"] == "diagnosis":
        raise Rejected(403, "grant_invalid", "诊断不可读取音频")
    if audio and job["speech"] == "local" and job["speech_model"] != providers.local_model():
        raise Rejected(409, "model_changed", "本机模型缺失或已更换，请检查配置并重新授权")
    return credential(db, job["account_id"], job[field], job[field + "_key"])


def expire_leases(db, owner):
    db.execute("""UPDATE analysis_tasks SET state=CASE WHEN cloud THEN 'pending' ELSE 'failed' END,
                reason=CASE WHEN cloud THEN '处理中断，外部受理待核对' ELSE '本机处理中断，可重新恢复' END
                WHERE account_id=%s AND state='running' AND lease_until<=clock_timestamp()""", (owner,))


def task(db, owner, purpose, scope, material, provider, model, key):
    # 在当前授权及凭据已核验后，按资料和模型版本复用成功结果。凭据轮换不改变资料。
    fingerprint = digest(scope, material, provider, model, None)
    row = db.execute("""SELECT * FROM analysis_tasks WHERE account_id=%s AND purpose=%s
                      AND fingerprint=%s""", (owner, purpose, fingerprint)).fetchone()
    if row and row["state"] == "done":
        return row
    if row and row["state"] == "pending":
        raise Rejected(409, "pending", "相同资料的请求待核对，禁止重新发送")
    cloud = provider in providers.HOSTS
    if cloud and db.execute("""SELECT 1 FROM analysis_tasks WHERE account_id=%s AND purpose=%s
                            AND scope=%s AND fingerprint<>%s AND state IN ('pending','running') AND cloud""",
                            (owner, purpose, scope, fingerprint)).fetchone():
        raise Rejected(409, "pending", "相同资料的请求仍在进行或待核对，不可切换凭据重发")
    if row and row["state"] == "deleted":
        # 新授权需要重新处理，不能把旧任务的空结果或旧授权带回新任务。
        db.execute("UPDATE analysis_tasks SET fingerprint=%s WHERE account_id=%s AND id=%s",
                   (digest(uuid4()), owner, row["id"]))
    elif row:
        return row
    return db.execute("""INSERT INTO analysis_tasks(id,account_id,purpose,scope,fingerprint,cloud)
                       VALUES (%s,%s,%s,%s,%s,%s) RETURNING *""",
                      (uuid4(), owner, purpose, scope, fingerprint, cloud)).fetchone()


def claim(db, job, unit):
    if unit["state"] != "ready":
        return None
    owner = job["account_id"]
    if unit["cloud"] and db.execute("""SELECT 1 FROM analysis_tasks WHERE account_id=%s AND purpose=%s
          AND scope=%s AND cloud AND state IN ('running','pending')""",
          (owner, unit["purpose"], unit["scope"])).fetchone():
        raise Rejected(409, "pending", "相同资料仍在处理或待核对，请勿重发")
    token = uuid4()
    row = db.execute("""UPDATE analysis_tasks SET claim=%s,state='running', attempts=attempts+1,
                      started_at=clock_timestamp(),lease_until=clock_timestamp()+interval '5 minutes',
                      reason=NULL,finished_at=NULL WHERE id=%s AND account_id=%s AND state='ready' RETURNING *""",
                     (token, unit["id"], owner)).fetchone()
    return row


def read_result(unit):
    if unit["state"] != "done":
        return None
    return vault.open_sealed(unit["account_id"], f"result:{unit['task_id']}", unit["result"])


def items(db, job):
    rows = db.execute("""SELECT i.*,t.state,t.reason,t.claim,t.attempts,t.result,t.finished_at,t.started_at
                       FROM analysis_items i JOIN analysis_tasks t ON i.task_id=t.id
                       WHERE i.job_id=%s AND i.account_id=%s ORDER BY i.start_ms""",
                      (job["id"], job["account_id"])).fetchall()
    for row in rows:
        row["lines"] = read_result(row) or []
    return rows


def watches(job):
    return vault.open_sealed(job["account_id"], f"watch:{job['id']}", job["watch"])


def hit(db, job, item, lines):
    owner = job["account_id"]
    for word in watches(job):
        for line in lines:
            for match in re.finditer(re.escape(word), line["text"], re.I):
                key = digest(job["source"], item["clip_id"], item["sha256"], word.casefold(),
                             line["start_ms"], match.start())
                db.execute("""INSERT INTO analysis_hits(account_id,fingerprint,clip_id,task_id,start_ms,word,notified_at)
                           VALUES (%s,%s,%s,%s,%s,%s,CASE WHEN %s THEN clock_timestamp() END)
                           ON CONFLICT (account_id,fingerprint) DO UPDATE SET
                           notified_at=COALESCE(analysis_hits.notified_at,EXCLUDED.notified_at)""",
                           (owner, key, item["clip_id"], item["task_id"], line["start_ms"],
                            vault.seal(owner, "hit:" + key, word), job["notify"]))
                db.execute("""INSERT INTO analysis_job_hits(account_id,job_id,fingerprint)
                           VALUES (%s,%s,%s) ON CONFLICT DO NOTHING""", (owner, job["id"], key))


def finish(pool, unit, state, reason):
    with pool.connection() as db:
        db.execute("""UPDATE analysis_tasks SET state=%s, reason=%s, finished_at=clock_timestamp()
                    WHERE id=%s AND claim=%s AND state='running'""",
                   (state, reason, unit["id"], unit["claim"]))


def execute(request, job_id, unit, material, item=None):
    pool = request.app.state.pool
    audio = unit["purpose"] == "audio"
    started = False
    ready_jobs = []
    try:
        with pool.connection() as db:
            job = access(db, current(db, request), job_id)
            if not db.execute("""SELECT 1 FROM analysis_tasks WHERE id=%s AND claim=%s
                              AND state='running' AND lease_until>clock_timestamp()""",
                              (unit["id"], unit["claim"])).fetchone():
                return
            secret = authorize(db, job, audio)
            if unit["purpose"] == "diagnosis" and material != metadata(db, job):
                raise Rejected(409, "changed", "事件资料已变更，请重新预览授权")
            event(db, "analysis_" + unit["purpose"] + ("_dispatch" if secret else "_local"), job["account_id"])
        started = True
        if audio:
            segments = providers.transcribe(job["speech_model"], secret, material)
            result = providers.format_lines(segments, item["start_ms"], end(item))
        else:
            result = providers.generate(job["writer"], job["writer_model"], secret, material,
                                        unit["purpose"] == "diagnosis")
        with pool.connection() as db:
            user = current(db, request)
            job = access(db, user, job_id)
            authorize(db, job, audio)
            sealed = vault.seal(job["account_id"], f"result:{unit['id']}", result)
            changed = db.execute("""UPDATE analysis_tasks SET state='done',result=%s,finished_at=clock_timestamp()
                                 WHERE id=%s AND claim=%s AND state='running' AND lease_until>clock_timestamp()""",
                                 (sealed, unit["id"], unit["claim"])).rowcount
            if audio and changed:
                # 同一片段正在转写时可以再建立另一项分析。按各自的授权、关注词与周期处理。
                for row in db.execute("""SELECT job_id FROM analysis_items
                                      WHERE task_id=%s AND account_id=%s""", (unit["id"], user["id"])):
                    try:
                        target = access(db, user, row["job_id"])
                        authorize(db, target, True)
                    except Rejected:
                        continue
                    hit(db, target, item, result)
                    ready_jobs.append(target["id"])
    except providers.ModelFailure as exc:
        unknown = unit["cloud"] and exc.uncertain
        finish(pool, unit, "pending" if unknown else "failed", exc.message)
        return
    except Exception as exc:
        # 不把 HTTP 错误对象、模型输出和原始异常文字交给 Web 或服务日志。
        unknown = unit["cloud"] and started
        reason = ("已经发出，结果待核对" if unknown else exc.message if isinstance(exc, Rejected)
                  else "模型服务或结果处理暂不可用")
        finish(pool, unit, "pending" if unknown else "failed", reason)
        return
    for target_id in ready_jobs:
        summarize(request, target_id)


def periods(job):
    length = job["period_minutes"] * 60000
    for start in range(job["start_ms"], job["end_ms"], length):
        yield start, min(job["end_ms"], start + length)


def overlap(item, start, stop):
    return item["start_ms"] < stop and end(item) > start


def coverage(rows, start, stop):
    cursor = start
    gaps = []
    for row in rows:
        if row["state"] != "done" or not overlap(row, start, stop):
            continue
        if cursor < row["start_ms"]:
            gaps.append([cursor, row["start_ms"]])
        cursor = min(stop, end(row))
    if cursor < stop:
        gaps.append([cursor, stop])
    return {"covered_ms": stop - start - sum(b-a for a, b in gaps), "gaps": gaps}


def link_period(db, job, start, stop, unit):
    db.execute("""INSERT INTO analysis_periods(account_id,job_id,start_ms,end_ms,task_id)
               VALUES (%s,%s,%s,%s,%s) ON CONFLICT (job_id,start_ms)
               DO UPDATE SET task_id=EXCLUDED.task_id""",
               (job["account_id"], job["id"], start, stop, unit["id"]))


def summarize(request, job_id, partial=False):
    """已选时段按周期补齐，失败的部分须由用户再次恢复。"""
    pool = request.app.state.pool
    try:
        with pool.connection() as db:
            job = access(db, current(db, request), job_id)
            if job["kind"] == "diagnosis":
                return
            ranges = list(periods(job))
            rows = items(db, job)
        for start, stop in ranges:
            selected = [r for r in rows if overlap(r, start, stop)]
            if not partial and any(r["state"] in ("ready", "running") for r in selected):
                continue
            completed = [r for r in selected if r["state"] == "done"]
            if not completed or stop > datetime.now(UTC).timestamp() * 1000:
                continue
            texts = [line["text"] for r in completed for line in r["lines"]
                     if line["start_ms"] < stop and line["end_ms"] > start]
            scope = digest(job["source"], start, stop)
            with pool.connection() as db:
                job = access(db, current(db, request), job_id)
                authorize(db, job, False)
                if not db.execute("""SELECT count(*) AS n FROM analysis_tasks
                                  WHERE id=ANY(%s) AND state='done'""",
                                  ([r["task_id"] for r in completed],)).fetchone()["n"] == len(completed):
                    return
                prev = db.execute("""SELECT t.state,t.fingerprint FROM analysis_periods p
                                  JOIN analysis_tasks t ON t.id=p.task_id
                                  WHERE p.job_id=%s AND p.start_ms=%s""", (job_id, start)).fetchone()
                if prev and prev["state"] in ("running", "pending"):
                    continue
                sources = [r["task_id"] for r in completed]
                unit = task(db, job["account_id"], "text", scope, digest(sources, texts),
                            job["writer"], job["writer_model"], job["writer_key"])
                if prev and prev["fingerprint"] == unit["fingerprint"] and unit["state"] != "ready":
                    continue
                link_period(db, job, start, stop, unit)
                db.execute("""INSERT INTO analysis_summary_sources(account_id,summary_id,source_id)
                            SELECT %s,%s,unnest(%s::uuid[]) ON CONFLICT DO NOTHING""",
                           (job["account_id"], unit["id"], sources))
                unit = claim(db, job, unit)
            if unit:
                execute(request, job_id, unit, texts)
    except (Rejected, psycopg.Error):
        # 授权或服务变化会在下一次查阅时展示，已完成片段独立保留。
        return


def metadata(db, job):
    rows = db.execute("""SELECT kind,at,confidence,false_alarm FROM health_events
                      WHERE device_id=%s AND at>=to_timestamp(%s/1000.0) AND at<to_timestamp(%s/1000.0)
                      AND kind IN ('lost','reconnected','capture_interrupted','permission_required',
                      'write_failed','storage_full','alert_failed','transfer_interrupted','loud',
                      'impact','glass','noise') ORDER BY at DESC,id LIMIT 50""",
                      (job["source"], job["start_ms"], job["end_ms"])).fetchall()
    return [{"kind": r["kind"], "at": r["at"].astimezone(UTC).isoformat(),
             "confidence": r["confidence"], "false_alarm": r["false_alarm"]} for r in rows]
