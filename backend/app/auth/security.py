"""凭据只在请求内使用。会话、短码和限流键使用独立上下文摘要。"""

import hashlib
import hmac
import os
import re
import secrets
from dataclasses import dataclass, field
from typing import Protocol
from urllib.parse import urlsplit
from uuid import UUID

from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from fastapi import Request, Response
from psycopg import Connection

from .schemas import Target

COOKIE = "__Host-roomguard"
SESSION_SECONDS = 7 * 24 * 3600
HASHER = PasswordHasher(time_cost=3, memory_cost=32768, parallelism=1)


class Rejected(Exception):
    def __init__(self, status: int, code: str, message: str):
        self.status, self.code, self.message = status, code, message


class DeliveryUnavailable(Exception):
    """发送通道拒绝、超时或暂未配置。"""


class Sender(Protocol):
    def send(self, channel: str, address: str, purpose: str, ref: str) -> str: ...


@dataclass(frozen=True)
class Settings:
    url: str = field(repr=False)
    secret: bytes = field(repr=False)
    origin: str

    def __post_init__(self):
        parsed = urlsplit(self.origin)
        if (parsed.scheme != "https" or not parsed.hostname or parsed.username is not None
                or self.origin != f"https://{parsed.netloc}" or len(self.secret) != 32):
            raise ValueError("请配置 HTTPS 页面来源和 32 字节独立随机密钥")

    @classmethod
    def from_env(cls, url: str) -> "Settings":
        key = os.environ.get("ROOMGUARD_AUTH_SECRET", "")
        if not re.fullmatch("[0-9a-fA-F]{64}", key):
            raise RuntimeError("ROOMGUARD_AUTH_SECRET 应为独立生成的 64 位十六进制字符串")
        return cls(url, bytes.fromhex(key), os.environ.get("ROOMGUARD_WEB_ORIGIN", ""))

    def digest(self, context: str, value: str) -> bytes:
        return hmac.digest(self.secret, f"{context}\0{value}".encode(), "sha256")

    def target_hash(self, target: Target) -> bytes:
        return self.digest(target.channel, target.address)


def verifies(encoded: str, password: str) -> bool:
    try:
        return HASHER.verify(encoded, password)
    except VerifyMismatchError:
        return False


def event(db: Connection, kind: str, account_id: UUID | None, actor: UUID | None = None):
    db.execute("INSERT INTO security_events (kind, account_id, actor_id) VALUES (%s, %s, %s)",
               (kind, account_id, actor))


def rate_limit(request: Request, action: str, subject: bytes, maximum: int, per_source: int):
    """先单独提交限流计数，业务事务失败时仍计入尝试。"""
    cfg = request.app.state.settings
    host = request.client.host if request.client else "unknown"
    keys = [(cfg.digest(f"source:{action}", host), per_source),
            (cfg.digest(f"target:{action}", subject.hex()), maximum)]
    with request.app.state.pool.connection() as db:
        for key, limit in keys:
            row = db.execute("""
                INSERT INTO auth_limits (bucket, attempts) VALUES (%s, 1)
                ON CONFLICT (bucket) DO UPDATE SET
                    attempts = CASE WHEN auth_limits.window_start <= now() - interval '10 minutes'
                                    THEN 1 ELSE auth_limits.attempts + 1 END,
                    window_start = CASE WHEN auth_limits.window_start <= now() - interval '10 minutes'
                                        THEN now() ELSE auth_limits.window_start END
                RETURNING attempts
            """, (key,)).fetchone()
            if row["attempts"] > limit:
                break
        else:
            return
    raise Rejected(429, "too_many_requests", "尝试过于频繁，请稍后再试")


def session_credentials(request: Request) -> tuple[str, bytes]:
    authorization = request.headers.get("authorization")
    cookie = request.cookies.get(COOKIE)
    if authorization is not None and cookie is not None:
        raise Rejected(401, "ambiguous_session", "请只使用一种会话凭据")
    if authorization is not None and authorization.startswith("Bearer "):
        client, token = "mobile", authorization[7:]
    elif cookie is not None:
        client, token = "web", cookie
    else:
        client, token = "mobile", ""
    if not re.fullmatch(r"[A-Za-z0-9_-]{43}", token):
        raise Rejected(401, "login_required", "请重新登录")
    return client, hashlib.sha256(token.encode()).digest()


def current(db: Connection, request: Request, *, admin: bool = False) -> dict:
    client, token_hash = session_credentials(request)
    # 同一账号的停用、改密和会话验证按相同的加锁顺序执行。
    user = db.execute("""
        SELECT a.*, s.device_id, s.client, s.token_hash
        FROM accounts a JOIN auth_sessions s ON a.id = s.account_id
        WHERE s.token_hash = %s AND s.client = %s AND a.enabled
        FOR UPDATE OF a
    """, (token_hash, client)).fetchone()
    if not user or not db.execute("""
        SELECT 1 FROM auth_sessions WHERE token_hash = %s AND revoked_at IS NULL
          AND expires_at > clock_timestamp()
    """, (token_hash,)).fetchone():
        raise Rejected(401, "session_expired", "登录已失效，请重新登录")
    # 同一浏览器的其他标签可能已经切换账号。页面声明只作前置校验，不能用来授予身份。
    expected = request.headers.get("x-roomguard-account")
    if expected is not None and expected != str(user["id"]):
        raise Rejected(401, "account_changed", "当前账号已变更，请重新载入")
    if admin and not user["is_admin"]:
        raise Rejected(403, "admin_required", "无管理权限")
    return user


def issue_session(db: Connection, response: Response, account_id: UUID, device_id: UUID,
                  client: str) -> dict:
    token = secrets.token_urlsafe(32)
    row = db.execute("""
        INSERT INTO auth_sessions (token_hash, account_id, device_id, client, expires_at)
        VALUES (%s, %s, %s, %s, clock_timestamp() + %s * interval '1 second')
        RETURNING expires_at
    """, (hashlib.sha256(token.encode()).digest(), account_id, device_id,
          client, SESSION_SECONDS)).fetchone()
    result = {"account_id": account_id, "expires_at": row["expires_at"]}
    if client == "web":
        response.set_cookie(COOKIE, token, secure=True, httponly=True, samesite="strict",
                            max_age=SESSION_SECONDS, path="/")
    else:
        result["access_token"] = token
    return result


def invalidate(db: Connection, account_id: UUID):
    """账号已加锁。提升版本还会让未消费的旧登录码和重置码失效。"""
    db.execute("UPDATE accounts SET auth_version = auth_version + 1 WHERE id = %s", (account_id,))
    db.execute("""UPDATE auth_sessions SET revoked_at = clock_timestamp()
                  WHERE account_id = %s AND revoked_at IS NULL""", (account_id,))


def public_account(user: dict) -> dict:
    address = user["address"]
    masked = (address[:1] + "•••@" + address.split("@")[-1] if user["channel"] == "email"
              else "•••" + address[-4:])
    return {"account_id": user["id"], "channel": user["channel"], "address": masked,
            "enabled": user["enabled"], "is_admin": user["is_admin"]}
