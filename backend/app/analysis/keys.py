"""个人空间 Key。主动验证不提交推理请求，换 Key 不沿用旧授权。"""

from uuid import uuid4

from fastapi import APIRouter, Request

from ..auth.security import Rejected, current, event, rate_limit, session_credentials, verifies
from . import providers, vault
from .schemas import Key, Provider, Remove, Version

router = APIRouter()


def ensure_version(db, owner, provider, version):
    row = db.execute("""SELECT version,status FROM analysis_keys
                     WHERE account_id=%s AND provider=%s""", (owner, provider)).fetchone()
    if (row["version"] if row else None) != version:
        raise Rejected(409, "key_changed", "凭据版本已变化，请刷新核对并重新授权")
    return row


def credential(db, owner, provider, version):
    if provider not in providers.HOSTS:
        if version:
            raise Rejected(422, "local_only", "本机模型无需云端凭据")
        return None
    row = ensure_version(db, owner, provider, version)
    if not row or row["status"] != "verified":
        raise Rejected(409, "unverified", "请先主动验证本账号的供应商凭据")
    return vault.load_key(owner, provider, version)


def revoke(db, owner, version):
    db.execute("""UPDATE analysis_jobs SET audio_revoked_at=clock_timestamp()
               WHERE account_id=%s AND speech_key=%s AND audio_revoked_at IS NULL""",
               (owner, version))
    db.execute("""UPDATE analysis_jobs SET text_revoked_at=clock_timestamp()
               WHERE account_id=%s AND writer_key=%s AND text_revoked_at IS NULL""",
               (owner, version))


def check_password(user, body):
    if not verifies(user["password_hash"], body.current_password.get_secret_value()):
        raise Rejected(403, "denied", "身份验证未通过")


@router.get("/config")
def config(request: Request):
    with request.app.state.pool.connection() as db:
        owner = current(db, request)["id"]
        keys = db.execute("""SELECT provider,version,mask,status FROM analysis_keys
                          WHERE account_id=%s ORDER BY provider""", (owner,)).fetchall()
        for key in keys:
            try:
                vault.load_key(owner, key["provider"], key["version"])
            except Rejected:
                key["status"] = "missing"
    return {"keys": keys, "local_model": providers.local_model()}


@router.post("/keys/{provider}")
def save(provider: Provider, body: Key, request: Request):
    value = body.secret.get_secret_value()
    version = uuid4()
    with request.app.state.pool.connection() as db:
        owner = current(db, request)["id"]
        ensure_version(db, owner, provider, body.version)
        vault.store_key(owner, provider, version, value)
        try:
            db.execute("""INSERT INTO analysis_keys(account_id,provider,version,mask,status)
                       VALUES (%s,%s,%s,%s,'unverified') ON CONFLICT (account_id,provider)
                       DO UPDATE SET version=EXCLUDED.version,mask=EXCLUDED.mask,status='unverified'""",
                       (owner, provider, version, "••••" + value[-4:]))
            if body.version:
                revoke(db, owner, body.version)
            event(db, "model_key_saved", owner)
            db.commit()
        except Exception:
            db.rollback()
            # 提交结果未知时保留保护区密文，防止删除已生效的凭据。
            raise
    if body.version:
        vault.remove_key(body.version)
    return {"version": version, "status": "unverified"}


@router.post("/keys/{provider}/verify")
def verify(provider: Provider, body: Version, request: Request):
    rate_limit(request, "verify_key", session_credentials(request)[1], 30, 120)
    with request.app.state.pool.connection() as db:
        owner = current(db, request)["id"]
        ensure_version(db, owner, provider, body.version)
        key = vault.load_key(owner, provider, body.version)
    success = providers.verify(provider, key)
    status = "verified" if success else "failed"
    with request.app.state.pool.connection() as db:
        owner = current(db, request)["id"]
        ensure_version(db, owner, provider, body.version)
        db.execute("""UPDATE analysis_keys SET status=%s WHERE account_id=%s AND version=%s""",
                   (status, owner, body.version))
        event(db, "model_key_" + status, owner)
    return {"status": status}


@router.post("/keys/{provider}/remove", status_code=204)
def remove(provider: Provider, body: Remove, request: Request):
    rate_limit(request, "analysis_delete", session_credentials(request)[1], 12, 90)
    with request.app.state.pool.connection() as db:
        user = current(db, request)
        owner = user["id"]
        check_password(user, body)
        ensure_version(db, owner, provider, body.version)
        revoke(db, owner, body.version)
        db.execute("DELETE FROM analysis_keys WHERE account_id=%s AND version=%s", (owner, body.version))
        event(db, "model_key_deleted", owner)
        vault.remove_key(body.version)
