"""身份入口。校验、挑战消费和账号写入共用同一数据库事务。"""

import hmac
import logging
import secrets
from uuid import uuid4

from fastapi import APIRouter, Request, Response
from psycopg import Connection

from .delivery import Delivery, Pending
from .schemas import (
    AccountRef, AccountView, Challenge, ChallengeAccepted, Change, Confirm, Login,
    LocalDelete, LocalVerification, Proof, Register, Reset, SecurityEvent, SessionIssued, Target,
)
from .security import (
    COOKIE, HASHER, DeliveryUnavailable, Rejected, Settings, current, event, invalidate,
    issue_session, public_account, rate_limit, session_credentials, verifies,
)

router = APIRouter(prefix="/auth", tags=["账号与会话"])


def account(db: Connection, target: Target):
    return db.execute("SELECT * FROM accounts WHERE channel = %s AND address = %s FOR UPDATE",
                      (target.channel, target.address)).fetchone()


@router.post("/challenges", status_code=202, response_model=ChallengeAccepted)
def challenge(body: Challenge, request: Request):
    state = request.app.state
    cfg: Settings = state.settings
    dest = cfg.target_hash(body)
    rate_limit(request, "challenge", dest, 6, 60)
    sender = state.sender
    if sender is None:
        raise DeliveryUnavailable()
    if isinstance(sender, Delivery):
        sender.check(body.channel, body.address)
    challenge_id = uuid4()
    with state.pool.connection() as db:
        if isinstance(sender, Delivery):
            # 正式发送按目标串行预约，不持有事务等待外部服务。
            db.execute("SELECT pg_advisory_xact_lock(%s)", (int.from_bytes(dest[:8], signed=True),))
            if db.execute("""
                SELECT 1 FROM verification_challenges WHERE target_hash = %s AND purpose = %s
                AND issued_at > clock_timestamp() - interval '60 seconds' LIMIT 1
            """, (dest, body.purpose)).fetchone():
                raise Rejected(429, "resend_limited", "同一用途请间隔 60 秒再获取验证码。")
        user = account(db, body)
        eligible = (not user if body.purpose == "register" else user and user["enabled"])
        row = db.execute("""
            INSERT INTO verification_challenges
                (id, target_hash, purpose, code_hash, account_id, auth_version, expires_at)
            VALUES (%s, %s, %s, %s, %s, %s, clock_timestamp() + interval '5 minutes')
            RETURNING expires_at
        """, (challenge_id, dest, body.purpose, secrets.token_bytes(32),
              user["id"] if user else None, user["auth_version"] if user else None)).fetchone()
    # 发送在事务之外。未被通道受理的挑战永远不能核销。
    if eligible:
        try:
            code = sender.send(body.channel, body.address, body.purpose, challenge_id.hex)
        except Pending:
            logging.getLogger(__name__).warning("验证码受理待核对 %s %s %s", body.channel,
                                                request.state.request_id, challenge_id.hex)
            raise Rejected(503, "delivery_pending", "通道受理情况待核对。本次验证码不可用，"
                           f"请勿重复提交。核对编号 {request.state.request_id}") from None
        except Exception:
            raise DeliveryUnavailable() from None
        with state.pool.connection() as db:
            db.execute("UPDATE verification_challenges SET delivered = true, code_hash = %s WHERE id = %s",
                       (cfg.digest(str(challenge_id), code), challenge_id))
    return {"challenge_id": challenge_id, "expires_at": row["expires_at"]}


def consume(db: Connection, cfg: Settings, body: Proof | Login, purpose: str, user: dict | None):
    row = db.execute("""
        SELECT * FROM verification_challenges
        WHERE id = %s AND target_hash = %s AND purpose = %s AND delivered
          AND consumed_at IS NULL AND expires_at > clock_timestamp() AND failed_attempts < 5
        FOR UPDATE
    """, (body.challenge_id, cfg.target_hash(body), purpose)).fetchone()
    error = Rejected(401, "invalid_proof", "验证码无效或已过期")
    if (not row or row["account_id"] != (user["id"] if user else None)
            or row["auth_version"] != (user["auth_version"] if user else None)):
        raise error
    if not hmac.compare_digest(row["code_hash"], cfg.digest(str(body.challenge_id), body.code)):
        db.execute("""UPDATE verification_challenges SET failed_attempts = failed_attempts + 1
                      WHERE id = %s""", (body.challenge_id,))
        if user and purpose == "login":
            event(db, "login_failed", user["id"])
        # 在任何业务写入之前仅提交本次失败，拒绝请求不会重置尝试次数。
        db.commit()
        raise error
    if not db.execute("""
        UPDATE verification_challenges SET consumed_at = clock_timestamp()
        WHERE id = %s AND expires_at > clock_timestamp() AND consumed_at IS NULL
        RETURNING id
    """, (body.challenge_id,)).fetchone():
        raise error


@router.post("/register", status_code=201, response_model=AccountRef)
def register(body: Register, request: Request):
    state = request.app.state
    cfg = state.settings
    rate_limit(request, "register", cfg.target_hash(body), 12, 90)
    with state.pool.connection() as db:
        consume(db, cfg, body, "register", None)
        invitation = (body.invitation or "").strip()
        new_id = uuid4()
        created = db.execute("""
            INSERT INTO accounts(id, channel, address, password_hash)
            VALUES (%s, %s, %s, %s) ON CONFLICT (channel, address) DO NOTHING RETURNING id
        """, (new_id, body.channel, body.address,
              HASHER.hash(body.password.get_secret_value()))).fetchone()
        if not created:
            raise Rejected(409, "registration_denied", "无法完成注册，请检查资料或前往登录")
        if invitation and not db.execute("""
            UPDATE invitations SET used_by = %s, used_at = clock_timestamp()
            WHERE code_hash = %s AND revoked_at IS NULL AND used_at IS NULL
              AND expires_at > clock_timestamp() RETURNING id
        """, (new_id, cfg.digest("invitation", invitation))).fetchone():
            raise Rejected(422, "invalid_invitation", "邀请码无效或已使用")
        event(db, "registered", new_id)
        return {"account_id": new_id}


@router.post("/login", response_model=SessionIssued, response_model_exclude_none=True)
def login(body: Login, request: Request, response: Response):
    state = request.app.state
    if body.client == "web" and request.headers.get("origin") != state.settings.origin:
        raise Rejected(403, "origin_required", "浏览器登录需要受信任的页面来源")
    rate_limit(request, "login", state.settings.target_hash(body), 15, 120)
    with state.pool.connection() as db:
        user = account(db, body)
        if body.password is not None:
            encoded = user["password_hash"] if user else state.dummy_hash
            accepted = verifies(encoded, body.password.get_secret_value())
        else:
            consume(db, state.settings, body, "login", user)
            accepted = True
        if not accepted or not user or not user["enabled"]:
            if user:
                event(db, "login_failed", user["id"])
                db.commit()
            raise Rejected(401, "login_failed", "登录失败，请检查凭据或账号状态")
        flags = db.execute("""
            SELECT EXISTS (SELECT 1 FROM auth_sessions WHERE account_id = %s) AS seen,
                   EXISTS (SELECT 1 FROM auth_sessions WHERE account_id = %s AND device_id = %s)
                       AS known_device
        """, (user["id"], user["id"], body.device_id)).fetchone()
        if flags["seen"] and not flags["known_device"]:
            event(db, "new_device_login", user["id"])
        event(db, "login_succeeded", user["id"])
        return issue_session(db, response, user["id"], body.device_id, body.client)


@router.get("/me", response_model=AccountView)
def me(request: Request):
    with request.app.state.pool.connection() as db:
        return public_account(current(db, request))


@router.get("/security-events", response_model=list[SecurityEvent])
def my_events(request: Request):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        return db.execute("""SELECT kind, happened_at FROM security_events
                             WHERE account_id = %s ORDER BY id DESC LIMIT 30""",
                          (user["id"],)).fetchall()


def verify_local(body: LocalVerification, request: Request, action: str):
    _, digest = session_credentials(request)
    rate_limit(request, "verify_local", digest, 8, 60)
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        if user["client"] != "web":
            raise Rejected(403, "web_required", "请在本机浏览器操作")
        if not verifies(user["password_hash"], body.current_password.get_secret_value()):
            event(db, action + "_denied", user["id"])
            db.commit()
            raise Rejected(401, "invalid_password", "当前密码不正确")
        event(db, action + "_verified", user["id"])
        return user["id"]


@router.post("/verify-local-delete")
def verify_local_delete(body: LocalDelete, request: Request):
    return {"clip_id": body.clip_id, "account_id": verify_local(body, request, "local_delete")}


@router.post("/verify-local-policy", response_model=AccountRef)
def verify_local_policy(body: LocalVerification, request: Request):
    return {"account_id": verify_local(body, request, "local_policy")}


@router.post("/password/change", response_model=SessionIssued, response_model_exclude_none=True)
def change_password(body: Change, request: Request, response: Response):
    state = request.app.state
    _, session_hash = session_credentials(request)
    rate_limit(request, "change", session_hash, 8, 60)
    with state.pool.connection() as db:
        user = current(db, request)
        if not verifies(user["password_hash"], body.current_password.get_secret_value()):
            event(db, "change_denied", user["id"])
            db.commit()
            raise Rejected(401, "invalid_password", "当前密码不正确")
        db.execute("UPDATE accounts SET password_hash = %s WHERE id = %s",
                   (HASHER.hash(body.new_password.get_secret_value()), user["id"]))
        invalidate(db, user["id"])
        event(db, "password_changed", user["id"])
        return issue_session(db, response, user["id"], user["device_id"], user["client"])


@router.post("/password/reset", status_code=204)
def reset_password(body: Reset, request: Request):
    state = request.app.state
    rate_limit(request, "reset", state.settings.target_hash(body), 12, 90)
    with state.pool.connection() as db:
        user = account(db, body)
        consume(db, state.settings, body, "reset", user)
        if not user or not user["enabled"]:
            raise Rejected(401, "invalid_proof", "验证码无效或已过期")
        db.execute("UPDATE accounts SET password_hash = %s WHERE id = %s",
                   (HASHER.hash(body.new_password.get_secret_value()), user["id"]))
        invalidate(db, user["id"])
        event(db, "password_reset", user["id"])


@router.post("/logout-all", status_code=204)
def logout_all(body: Confirm, request: Request, response: Response):
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        invalidate(db, user["id"])
        event(db, "logged_out_all", user["id"])
    if user["client"] == "web":
        response.delete_cookie(COOKIE, path="/", secure=True, httponly=True, samesite="strict")
