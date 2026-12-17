"""管理员只能管理普通账号状态和邀请码。"""

import secrets
from uuid import UUID, uuid4

from fastapi import APIRouter, Query, Request

from .schemas import AccountPage, AccountState, AccountStatus, InvitationCreated, InvitationPage
from .security import Rejected, current, event, invalidate, public_account

router = APIRouter(prefix="/admin", tags=["账号管理"])


@router.get("/accounts", response_model=AccountPage)
def accounts(request: Request, after: UUID | None = None, limit: int = Query(30, ge=1, le=100)):
    with request.app.state.pool.connection() as db:
        current(db, request, admin=True)
        records = db.execute("""
            SELECT id, channel, address, enabled, is_admin FROM accounts
            WHERE (%s::uuid IS NULL OR id > %s) ORDER BY id LIMIT %s
        """, (after, after, limit + 1)).fetchall()
        return {"items": [public_account(row) for row in records[:limit]],
                "next": records[limit - 1]["id"] if len(records) > limit else None}


@router.patch("/accounts/{account_id}", response_model=AccountState)
def set_enabled(account_id: UUID, body: AccountStatus, request: Request):
    with request.app.state.pool.connection() as db:
        actor = current(db, request, admin=True)
        user = db.execute("""SELECT id, enabled FROM accounts
                             WHERE id = %s AND NOT is_admin FOR UPDATE""", (account_id,)).fetchone()
        if not user:
            raise Rejected(404, "not_found", "找不到可管理的账号")
        if user["enabled"] != body.enabled:
            db.execute("UPDATE accounts SET enabled = %s WHERE id = %s", (body.enabled, account_id))
            invalidate(db, account_id)
            event(db, "account_enabled" if body.enabled else "account_disabled", account_id,
                  actor["id"])
        return {"account_id": account_id, "enabled": body.enabled}


@router.post("/invitations", status_code=201, response_model=InvitationCreated)
def create_invitation(request: Request):
    state = request.app.state
    with state.pool.connection() as db:
        actor = current(db, request, admin=True)
        code = secrets.token_urlsafe(18)
        row = db.execute("""
            INSERT INTO invitations(id, code_hash, created_by, expires_at)
            VALUES (%s, %s, %s, clock_timestamp() + interval '7 days') RETURNING id, expires_at
        """, (uuid4(), state.settings.digest("invitation", code), actor["id"])).fetchone()
        event(db, "invitation_created", actor["id"], actor["id"])
        return {**row, "code": code}


@router.get("/invitations", response_model=InvitationPage)
def list_invitations(request: Request, after: UUID | None = None,
                     limit: int = Query(30, ge=1, le=100)):
    with request.app.state.pool.connection() as db:
        current(db, request, admin=True)
        rows = db.execute("""
            SELECT id, created_at, expires_at, used_at, revoked_at FROM invitations
            WHERE (%s::uuid IS NULL OR id > %s) ORDER BY id LIMIT %s
        """, (after, after, limit + 1)).fetchall()
        return {"items": rows[:limit],
                "next": rows[limit - 1]["id"] if len(rows) > limit else None}


@router.post("/invitations/{invitation_id}/revoke", status_code=204)
def revoke_invitation(invitation_id: UUID, request: Request):
    with request.app.state.pool.connection() as db:
        actor = current(db, request, admin=True)
        if not db.execute("""
            UPDATE invitations SET revoked_at = clock_timestamp()
            WHERE id = %s AND used_at IS NULL AND revoked_at IS NULL RETURNING id
        """, (invitation_id,)).fetchone():
            raise Rejected(404, "not_found", "找不到可撤销的邀请码")
        event(db, "invitation_revoked", actor["id"], actor["id"])
