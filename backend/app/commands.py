"""控制意图与真机实际报告分离。执行授权只能在有效的原会话内领取一次。"""
import hashlib
import secrets
from typing import Literal
from uuid import UUID, uuid4

from fastapi import APIRouter, Request
from pydantic import Field, SecretStr

from .auth.schemas import Confirm
from .auth.security import Rejected, current, event, rate_limit, session_credentials, verifies
from .devices.schemas import DeviceProof
from .health import TIMEOUT, owned

router = APIRouter(prefix="/api/v1/devices", tags=["受控请求与回执"])
Kind = Literal["query", "local_only", "resume", "recover", "lock", "stop"]


class Intent(Confirm):
    kind: Kind
    controller_key: SecretStr | None = Field(default=None, min_length=43, max_length=43)
    current_password: SecretStr | None = Field(default=None, max_length=128)


class Receipt(DeviceProof):
    role_version: int = Field(ge=0, strict=True)
    session: str | None = Field(default=None, max_length=96)
    state: Literal["received", "running", "success", "failed"]
    reason: Literal["denied", "inactive", "unsupported", "error", "expired"] | None = None


def permitted(row, kind):
    if row["role"] != "monitor":
        return False
    if kind == "query":
        return True
    snap = row["snapshot"]
    if not snap or not snap.get("session") or row["checked_at"]-row["received_at"] >= TIMEOUT:
        return False
    if abs(row["observed_at"]-row["checked_at"]) >= TIMEOUT:
        return False
    if kind == "lock":
        return snap.get("lock_allowed") is True
    if kind in ("resume", "recover") and not snap.get("share_allowed"):
        return False
    return snap["capture"] == "capturing" or (kind == "stop" and snap["capture"] == "interrupted")


@router.post("/{device_id}/commands")
def command(device_id: UUID, body: Intent, request: Request):
    _, key = session_credentials(request)
    rate_limit(request, "commands", key, 12, 60)
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        row = owned(db, user, device_id)
        controller_id = controller_version = None
        if user["client"] == "mobile":
            binding = db.execute("""SELECT id,role_version,device_key_hash FROM devices
                WHERE account_id=%s AND installation_id=%s AND paired_at IS NOT NULL
                AND revoked_at IS NULL AND role='controller'""", (user["id"], user["device_id"])).fetchone()
            if not binding or not body.controller_key or not secrets.compare_digest(
                    binding["device_key_hash"], hashlib.sha256(body.controller_key.get_secret_value().encode()).digest()):
                raise Rejected(403, "controller_required", "请先在本机配对并确认主控角色")
            controller_id, controller_version = binding["id"], binding["role_version"]
        if not permitted(row, body.kind):
            raise Rejected(409, "needs_local", "需在原机检查监测会话、时钟或本次授权")
        if body.kind == "stop" and (not body.current_password or
                not verifies(user["password_hash"], body.current_password.get_secret_value())):
            event(db, "stop_denied", user["id"])
            db.commit()
            raise Rejected(401, "invalid_password", "请验证当前密码")
        if db.execute("""SELECT 1 FROM device_commands WHERE device_id=%s AND kind=%s
            AND state IN ('sent','received','running') AND expires_at>clock_timestamp()""",
                      (device_id, body.kind)).fetchone():
            raise Rejected(409, "already_pending", "已有同类命令在等待设备回执")
        action = db.execute("""INSERT INTO device_commands(id,device_id,actor,kind,role_version,session,
            controller_id,controller_version,expires_at)
            VALUES (%s,%s,%s,%s,%s,%s,%s,%s,clock_timestamp() + %s * interval '1 second')
            RETURNING id,device_id,kind,created_at,expires_at,state,session""",
            (uuid4(), device_id, key, body.kind, row["role_version"],
             None if body.kind == "query" else row["snapshot"]["session"], controller_id, controller_version,
             300 if body.kind == "query" else 40)).fetchone()
        event(db, "command_" + body.kind, user["id"])
        return action


def authorized(db, item, target):
    if not db.execute("""SELECT 1 FROM auth_sessions a WHERE a.token_hash=%s
        AND a.revoked_at IS NULL AND a.expires_at>clock_timestamp()
        AND (a.client='web' OR EXISTS(SELECT 1 FROM devices d WHERE d.id=%s AND d.role_version=%s
        AND d.account_id=a.account_id AND d.installation_id=a.device_id AND d.role='controller'
        AND d.paired_at IS NOT NULL AND d.revoked_at IS NULL))""",
        (item["actor"], item["controller_id"], item["controller_version"])).fetchone():
        return False
    return item["role_version"] == target["role_version"] and (item["kind"] == "query" or
        (item["session"] == (target["snapshot"] or {}).get("session") and permitted(target, item["kind"])))


def pending(db, user, device):
    target = owned(db, user, device)
    actions = db.execute("""SELECT *,expires_at<=clock_timestamp() AS expired FROM device_commands
        WHERE device_id=%s AND state IN ('sent','received','running') ORDER BY created_at FOR UPDATE""",
                         (device,)).fetchall()
    result = []
    for item in actions:
        if item["expired"]:
            change(db, item["id"], "timeout", "expired")
        elif item["state"] != "running" and not authorized(db, item, target):
            change(db, item["id"], "failed", "inactive")
        elif item["state"] == "sent":
            result.append({k: item[k] for k in ("id", "kind", "session", "created_at", "expires_at", "state")})
    return result


def change(db, identity, state, reason):
    db.execute("""UPDATE device_commands SET state=%s,reason=%s,changed_at=clock_timestamp()
        WHERE id=%s""", (state, reason, identity))


@router.post("/{device_id}/commands/{command_id}/receipt")
def receipt(device_id: UUID, command_id: UUID, body: Receipt, request: Request):
    from .devices.routes import mobile_user, verified_device
    with request.app.state.pool.connection() as db:
        user = mobile_user(db, request)
        bound = verified_device(db, user, device_id, body)
        item = db.execute("""SELECT *, expires_at<=clock_timestamp() AS expired FROM device_commands
            WHERE device_id=%s AND id=%s FOR UPDATE""", (device_id, command_id)).fetchone()
        if (not item or bound["role"] != "monitor" or bound["role_version"] != body.role_version
                or item["role_version"] != body.role_version or item["session"] != body.session):
            raise Rejected(404, "command_missing", "目标或回执无效")
        late = item["expired"] or item["state"] == "timeout"
        if item["state"] in ("failed", "success"):
            raise Rejected(409, "terminal", "此命令已结算")
        if late:
            state, reason = "timeout", "expired"
        # 已领取后只登记原机实际结果，停止操作本身会清空随后心跳中的会话。
        elif item["state"] != "running" and not authorized(db, item, owned(db, user, device_id)):
            state, reason = "failed", "inactive"
        else:
            valid = {"sent": "received", "received": "running", "running": "success"}
            if body.state != "failed" and valid.get(item["state"]) != body.state:
                raise Rejected(409, "receipt_order", "回执顺序错误或执行许可已使用")
            state, reason = body.state, body.reason
        db.execute("""INSERT INTO command_receipts(command_id,state,reason,late)
                      VALUES (%s,%s,%s,%s) ON CONFLICT DO NOTHING""",
                   (command_id, body.state, body.reason, late))
        change(db, command_id, state, reason)
        return {"id": command_id, "state": state, "reason": reason, "expires_at": item["expires_at"]}
