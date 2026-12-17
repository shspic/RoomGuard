"""所有设备操作均从有效账号会话解析归属。"""

import hashlib
import hmac
import secrets
from datetime import timedelta
from uuid import UUID, uuid4

from fastapi import APIRouter, Query, Request
from psycopg import Connection
from psycopg.types.json import Jsonb

from ..auth.security import Rejected, current, event, rate_limit, session_credentials, verifies
from .. import commands, health
from .schemas import (
    Binding, DeviceProof, RoleChange, Unbind,
    DevicePage, DeviceReport, DeviceStatus, DeviceSummary, PairingConfirmation,
    PairingOffer, PairingRequest, PairingResult, ReportReceipt, Snapshot,
)

router = APIRouter(prefix="/devices", tags=["设备与配对"])
REPORT_TIMEOUT = health.TIMEOUT
UNKNOWN = Snapshot(capture="unknown", writing="unknown", transmission="unknown",
                   sound_alert="unknown", last_reliable_write_at=None)
RECOVERY = {
    "permission_required": "请在手机本机检查麦克风权限",
    "capture_interrupted": "请在手机本机检查通话和采集状态",
    "write_failed": "请在手机检查存储权限与剩余空间",
    "storage_full": "请在手机检查剩余空间与录音留存设置",
    "transfer_interrupted": "请检查手机与主控之间的网络",
    "alert_failed": "请在手机检查声音告警状态",
}


def mobile_user(db: Connection, request: Request) -> dict:
    user = current(db, request)
    if user["client"] != "mobile":
        raise Rejected(403, "mobile_required", "请在目标手机本机操作")
    return user


def device_missing() -> Rejected:
    return Rejected(404, "device_not_found", "找不到可访问的配对设备")


@router.post("/pairings", status_code=201, response_model=PairingOffer)
def start_pairing(body: PairingRequest, request: Request):
    state = request.app.state
    _, session_hash = session_credentials(request)
    rate_limit(request, "pairing", session_hash, 10, 90)
    with state.pool.connection() as db:
        user = mobile_user(db, request)
        pairing_id = uuid4()
        proof = secrets.token_urlsafe(32)
        # 续申请会轮换证明。其他仍有效的手机会话不能覆盖本机正在核对的申请。
        row = db.execute("""
            INSERT INTO devices (id, account_id, installation_id, name, platform, role,
                                 pairing_id, session_hash, proof_hash, expires_at)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, clock_timestamp() + interval '5 minutes')
            ON CONFLICT (account_id, installation_id) WHERE revoked_at IS NULL
            DO UPDATE SET name = EXCLUDED.name, platform = EXCLUDED.platform, role = EXCLUDED.role,
                          pairing_id = EXCLUDED.pairing_id, session_hash = EXCLUDED.session_hash,
                          proof_hash = EXCLUDED.proof_hash, expires_at = EXCLUDED.expires_at
            WHERE devices.paired_at IS NULL AND (
                devices.session_hash = EXCLUDED.session_hash OR devices.expires_at <= clock_timestamp()
                OR NOT EXISTS (SELECT 1 FROM auth_sessions s WHERE s.token_hash = devices.session_hash
                               AND s.revoked_at IS NULL AND s.expires_at > clock_timestamp())
            )
            RETURNING pairing_id, name, platform, role, expires_at
        """, (uuid4(), user["id"], user["device_id"], body.name, body.platform, body.role,
              pairing_id, session_hash, state.settings.digest(f"pairing:{pairing_id}", proof))).fetchone()
        if not row:
            raise Rejected(409, "pairing_conflict", "本机已配对或有其他会话正在配对")
        return {**row, "proof": proof}


@router.post("/pairings/{pairing_id}/confirm", response_model=PairingResult)
def confirm_pairing(pairing_id: UUID, body: PairingConfirmation, request: Request):
    state = request.app.state
    with state.pool.connection() as db:
        user = mobile_user(db, request)
        proof_hash = state.settings.digest(f"pairing:{pairing_id}", body.proof.get_secret_value())
        key = secrets.token_urlsafe(32)
        row = db.execute("""
            UPDATE devices SET paired_at = clock_timestamp(), device_key_hash = %s,
                               session_hash = NULL, proof_hash = NULL
            WHERE pairing_id = %s AND account_id = %s AND installation_id = %s
              AND session_hash = %s AND proof_hash = %s AND expires_at > clock_timestamp()
              AND paired_at IS NULL AND revoked_at IS NULL
            RETURNING id AS device_id, name, platform, role, paired_at
        """, (hashlib.sha256(key.encode()).digest(), pairing_id, user["id"], user["device_id"],
              user["token_hash"], proof_hash)).fetchone()
        if not row:
            raise Rejected(404, "pairing_unavailable", "配对申请无效，请在原手机重新发起")
        event(db, "device_paired", user["id"], user["id"])
        return {**row, "device_key": key}


# 列表与单设备查询共用归属、撤销和时间判断。只读取对主控可见的字段。
DEVICE_VIEW = """
    SELECT d.id AS device_id, d.name, d.platform, d.role, d.paired_at,
           s.connected_at AS last_connected_at, s.received_at AS last_report_at,
           s.last_issue, s.last_issue_at, s.sequence, s.observed_at, s.snapshot,
           statement_timestamp() AS checked_at
    FROM devices d LEFT JOIN device_status s ON d.id = s.device_id AND d.role_version = s.role_version
    WHERE d.account_id = %s AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL
"""


def summary(row: dict) -> DeviceSummary:
    received = row["last_report_at"]
    if received is None:
        connection = "unknown"
    elif row["checked_at"] - received >= REPORT_TIMEOUT:
        connection = "lost"
    else:
        connection = "online"
    return DeviceSummary(
        device_id=row["device_id"], name=row["name"], role=row["role"], platform=row["platform"],
        paired_at=row["paired_at"], connection=connection, last_connected_at=row["last_connected_at"],
        last_report_at=received, last_issue=row["last_issue"], last_issue_at=row["last_issue_at"],
    )


@router.get("", response_model=DevicePage)
def list_devices(request: Request, after: UUID | None = None, limit: int = Query(30, ge=1, le=100)):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        rows = db.execute(DEVICE_VIEW + """
            AND (%s::uuid IS NULL OR d.id > %s) ORDER BY d.id LIMIT %s
        """, (user["id"], after, after, limit + 1)).fetchall()
        return DevicePage(items=[summary(row) for row in rows[:limit]],
                          next=rows[limit - 1]["device_id"] if len(rows) > limit else None)


@router.get("/{device_id}/status", response_model=DeviceStatus)
def status(device_id: UUID, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        row = db.execute(DEVICE_VIEW + " AND d.id = %s", (user["id"], device_id)).fetchone()
        if not row:
            raise device_missing()
        info = summary(row)
        snapshot = Snapshot.model_validate(row["snapshot"]) if row["snapshot"] else None
        live = UNKNOWN
        if snapshot is None:
            step = "尚无设备报告，请检查手机是否在线并已启动相应任务"
        elif info.connection == "lost":
            step = "已失联，请检查手机电量、网络和应用状态"
        elif abs(row["checked_at"] - row["observed_at"]) >= REPORT_TIMEOUT:
            step = "设备时间与接收时间不符，请核对时钟和网络延迟"
        else:
            live = snapshot
            step = RECOVERY.get(live.issue(), "查看最新设备报告")
        return DeviceStatus(
            **info.model_dump(), source="device_report" if snapshot else None,
            observed_at=row["observed_at"], sequence=row["sequence"],
            last_snapshot=snapshot, current=live, next_step=step,
        )


def verified_device(db: Connection, user: dict, device_id: UUID, proof: DeviceProof) -> dict:
    device = db.execute("""
        SELECT d.id AS device_id, d.name, d.platform, d.paired_at, d.device_key_hash,
               d.role, d.role_version, COALESCE(s.sequence, 0) AS last_sequence
        FROM devices d LEFT JOIN device_status s ON s.device_id = d.id
        WHERE d.id = %s AND d.account_id = %s AND d.installation_id = %s
          AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL FOR UPDATE OF d
    """, (device_id, user["id"], user["device_id"])).fetchone()
    key_hash = hashlib.sha256(proof.device_key.get_secret_value().encode()).digest()
    if not device or not hmac.compare_digest(device.pop("device_key_hash"), key_hash):
        raise device_missing()
    return device


@router.post("/{device_id}/verify", response_model=Binding)
def verify_binding(device_id: UUID, body: DeviceProof, request: Request):
    with request.app.state.pool.connection() as db:
        return verified_device(db, mobile_user(db, request), device_id, body)


@router.post("/{device_id}/role", response_model=Binding)
def change_role(device_id: UUID, body: RoleChange, request: Request):
    with request.app.state.pool.connection() as db:
        user = mobile_user(db, request)
        device = verified_device(db, user, device_id, body)
        if body.role_version != device["role_version"] or device["role"] == body.role:
            raise Rejected(409, "role_changed", "角色已变化，请刷新后核对")
        db.execute("UPDATE devices SET role=%s, role_version=role_version+1 WHERE id=%s",
                   (body.role, device_id))
        event(db, "device_role_changed", user["id"], user["id"])
        return {**device, "role": body.role, "role_version": body.role_version + 1}


@router.post("/{device_id}/reports", response_model=ReportReceipt)
def report(device_id: UUID, body: DeviceReport, request: Request):
    with request.app.state.pool.connection() as db:
        user = mobile_user(db, request)
        device = verified_device(db, user, device_id, body)
        if device["role"] != "monitor":
            raise Rejected(403, "monitor_required", "只有监测端能上报采集状态")
        if body.role_version != device["role_version"]:
            raise Rejected(409, "role_changed", "请核对当前监测角色")
        issue = body.snapshot.issue()
        health.lost(db, device_id)
        # 同一配对的序号跨重连递增，乱序和重复报告均不延长在线时长。
        receipt = db.execute("""
            INSERT INTO device_status (device_id, sequence, connected_at, received_at, observed_at,
                                       snapshot, last_issue, last_issue_at, role_version)
            VALUES (%s, %s, statement_timestamp(), statement_timestamp(), %s, %s, %s, %s, %s)
            ON CONFLICT (device_id) DO UPDATE SET
                sequence = EXCLUDED.sequence, received_at = EXCLUDED.received_at,
                role_version = EXCLUDED.role_version,
                connected_at = CASE WHEN EXCLUDED.role_version != device_status.role_version
                                    OR EXCLUDED.received_at - device_status.received_at >= %s
                                    THEN EXCLUDED.received_at ELSE device_status.connected_at END,
                observed_at = EXCLUDED.observed_at, snapshot = EXCLUDED.snapshot,
                last_issue = COALESCE(EXCLUDED.last_issue, device_status.last_issue),
                last_issue_at = COALESCE(EXCLUDED.last_issue_at, device_status.last_issue_at)
            WHERE EXCLUDED.sequence > device_status.sequence
            RETURNING sequence, received_at
        """, (device_id, body.sequence, body.observed_at, Jsonb(body.snapshot.model_dump(mode="json")),
              issue, body.observed_at if issue else None, body.role_version, REPORT_TIMEOUT)).fetchone()
        if not receipt:
            raise Rejected(409, "stale_report", "报告序号已使用或早于当前记录")
        health.record(db, device_id, body, receipt)
        receipt["commands"] = commands.pending(db, user, device_id)
        return receipt


@router.post("/{device_id}/unbind", status_code=204)
def unbind(device_id: UUID, body: Unbind, request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        row = db.execute("""SELECT d.id FROM devices d
            WHERE d.id=%s AND d.account_id=%s AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL
            FOR UPDATE OF d""", (device_id, user["id"])).fetchone()
        if not row:
            raise device_missing()
        if body.device_key and user["client"] == "mobile":
            verified_device(db, user, device_id, DeviceProof(device_key=body.device_key))
        else:
            rate_limit(request, "unbind", user["token_hash"], 6, 60)
            if not body.current_password or not verifies(user["password_hash"], body.current_password.get_secret_value()):
                event(db, "unbind_denied", user["id"])
                db.commit()
                raise Rejected(401, "invalid_password", "远程解绑须验证当前密码")
        removed = db.execute("""
            UPDATE devices SET revoked_at = clock_timestamp(), device_key_hash = NULL
            WHERE id = %s AND account_id = %s AND paired_at IS NOT NULL AND revoked_at IS NULL
            RETURNING id
        """, (device_id, user["id"])).fetchone()
        if not removed:
            raise device_missing()
        event(db, "device_unbound", user["id"], user["id"])
