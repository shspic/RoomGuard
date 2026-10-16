from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import secrets
from uuid import uuid4

from argon2 import PasswordHasher
from argon2.exceptions import InvalidHashError, VerificationError
from fastapi import HTTPException
from sqlalchemy import create_engine, event, select, update
from sqlalchemy.orm import sessionmaker
from sqlalchemy.dialects.postgresql import insert as postgres_insert
from sqlalchemy.dialects.sqlite import insert as sqlite_insert

from .config import Settings
from .models import (
    Account, Audit, Base, Command, Confirmation, Device, DeviceBoot,
    Event, Pairing, RateBucket, UserSession,
)
from .schemas import CommandAck, DeviceReport, NewCommand


def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def identifier() -> str:
    return str(uuid4())


def fingerprint(value: dict) -> str:
    return digest(json.dumps(value, sort_keys=True, separators=(",", ":")))


def audit(db, kind, now, account_id=None, device_id=None):
    db.add(Audit(id=identifier(), kind=kind, created_at=now,
                 account_id=account_id, device_id=device_id))


class Store:
    def __init__(self, settings: Settings, initialize: bool = False):
        settings.validate()
        self.settings = settings
        self.passwords = PasswordHasher()
        self.dummy_hash = self.passwords.hash(secrets.token_urlsafe(32))
        args = {}
        if settings.database_url.startswith("sqlite:"):
            args = {"check_same_thread": False, "autocommit": False, "timeout": 10}
            if settings.database_url.startswith("sqlite:///"):
                filename = settings.database_url.removeprefix("sqlite:///")
                if filename != ":memory:":
                    Path(filename).parent.mkdir(parents=True, exist_ok=True)
        self.engine = create_engine(settings.database_url, connect_args=args)
        if settings.database_url.startswith("sqlite:"):
            @event.listens_for(self.engine, "connect")
            def foreign_keys(connection, _):
                previous = connection.autocommit
                connection.autocommit = True
                connection.execute("PRAGMA foreign_keys=ON")
                connection.autocommit = previous
        self.sessions = sessionmaker(self.engine, expire_on_commit=False)
        if initialize:
            Base.metadata.create_all(self.engine)

    @contextmanager
    def tx(self):
        with self.sessions() as db:
            try:
                yield db
                db.commit()
            except Exception:
                db.rollback()
                raise

    def check_password(self, encoded, password):
        try:
            return self.passwords.verify(encoded, password)
        except (VerificationError, InvalidHashError):
            return False

    def create_account(self, username, password):
        if not 1 <= len(username.strip()) <= 80 or not 12 <= len(password) <= 256:
            raise ValueError("用户名长度应为 1 至 80，密码长度应为 12 至 256")
        with self.tx() as db:
            account = Account(id=identifier(), username=username.strip().casefold(),
                              password_hash=self.passwords.hash(password))
            db.add(account)
            db.flush()
            return account.id

    def rate_limit(self, key, now, limit=5, window=600):
        with self.tx() as db:
            hashed = digest(key)
            insert = postgres_insert if self.engine.dialect.name == "postgresql" else sqlite_insert
            db.execute(insert(RateBucket).values(key=hashed, starts_at=now, hits=0)
                       .on_conflict_do_nothing(index_elements=["key"]))
            db.execute(update(RateBucket).where(
                RateBucket.key == hashed, RateBucket.starts_at <= now - window,
            ).values(starts_at=now, hits=0))
            result = db.execute(update(RateBucket).where(
                RateBucket.key == hashed, RateBucket.hits < limit,
            ).values(hits=RateBucket.hits + 1))
            if result.rowcount != 1:
                raise HTTPException(429, "请求过于频繁，请稍后重试")

    def put_event(self, device_id, body):
        payload = body.model_dump(mode="json")
        with self.tx() as db:
            insert = postgres_insert if self.engine.dialect.name == "postgresql" else sqlite_insert
            db.execute(insert(Event).values(id=str(body.event_id), device_id=device_id,
                       occurred_at=body.occurred_at, kind=body.kind, data=payload,
                       false_positive=False).on_conflict_do_nothing(index_elements=["id"]))
            existing = db.get(Event, str(body.event_id))
            if existing.device_id != device_id or existing.data != payload:
                raise HTTPException(409, "事件标识已用于不同记录")
        return {"event_id": str(body.event_id), "stored": True}

    def login(self, username, password, kind, now):
        with self.tx() as db:
            account = db.scalar(select(Account).where(
                Account.username == username.strip().casefold()))
            valid = self.check_password(
                account.password_hash if account else self.dummy_hash, password)
            if not valid:
                audit(db, "LOGIN_FAILED", now, account.id if account else None)
                db.commit()
                raise HTTPException(401, "用户名或密码错误")
            if self.passwords.check_needs_rehash(account.password_hash):
                account.password_hash = self.passwords.hash(password)
            token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
            db.add(UserSession(digest=digest(token), account_id=account.id, kind=kind,
                               csrf_digest=digest(csrf),
                               expires_at=now + self.settings.session_seconds))
            audit(db, "LOGIN_SUCCEEDED", now, account.id)
            return token, csrf, account.id

    def user_session(self, token, now):
        with self.tx() as db:
            session = db.get(UserSession, digest(token))
            if session is None or session.expires_at <= now:
                raise HTTPException(401, "登录已失效")
            return session

    def owned_device(self, db, device_id, account_id, paired=True):
        device = db.get(Device, device_id)
        if device is None or device.account_id != account_id or (paired and not device.paired):
            raise HTTPException(404, "设备不存在或无访问权限")
        return device

    def device_identity(self, token):
        with self.tx() as db:
            device = db.scalar(select(Device).where(
                Device.credential_digest == digest(token), Device.paired.is_(True)))
            if device is None:
                raise HTTPException(401, "设备授权已失效")
            return device.id

    def create_pairing(self, account_id, now):
        code = secrets.token_urlsafe(32)
        with self.tx() as db:
            db.add(Pairing(digest=digest(code), account_id=account_id,
                           expires_at=now + self.settings.pairing_seconds, used=False))
            audit(db, "PAIRING_CREATED", now, account_id)
        return code

    def pair_device(self, account_id, body, now):
        token, device_id = secrets.token_urlsafe(32), identifier()
        with self.tx() as db:
            result = db.execute(update(Pairing).where(
                Pairing.digest == digest(body.code), Pairing.account_id == account_id,
                Pairing.expires_at > now, Pairing.used.is_(False),
            ).values(used=True))
            if result.rowcount != 1:
                raise HTTPException(409, "配对材料无效、过期或已使用")
            db.add(Device(id=device_id, account_id=account_id, name=body.name.strip(),
                          platform=body.platform, credential_digest=digest(token),
                          paired=True, desired_state="UNSPECIFIED", report_seq=-1,
                          channel_generation=0, unreachable_notified=False))
            audit(db, "DEVICE_PAIRED", now, account_id, device_id)
        return {"device_id": device_id, "device_token": token}

    def confirm(self, session, body, now):
        with self.tx() as db:
            self.owned_device(db, str(body.device_id), session.account_id)
            account = db.get(Account, session.account_id)
            if not self.check_password(account.password_hash, body.password):
                audit(db, "CONFIRMATION_FAILED", now, account.id, str(body.device_id))
                db.commit()
                raise HTTPException(403, "身份验证失败")
            token = secrets.token_urlsafe(32)
            db.add(Confirmation(digest=digest(token), session_digest=session.digest,
                                device_id=str(body.device_id), action=body.action,
                                expires_at=now + self.settings.confirmation_seconds,
                                used=False))
            audit(db, "CONFIRMATION_CREATED", now, account.id, str(body.device_id))
        return token

    def consume_confirmation(self, db, token, session, device_id, action, now):
        result = db.execute(update(Confirmation).where(
            Confirmation.digest == digest(token or ""),
            Confirmation.session_digest == session.digest,
            Confirmation.device_id == device_id, Confirmation.action == action,
            Confirmation.expires_at > now, Confirmation.used.is_(False),
        ).values(used=True))
        if result.rowcount != 1:
            raise HTTPException(403, "需要对应操作的有效身份验证及二次确认")

    def unbind(self, session, device_id, body, now):
        with self.tx() as db:
            device = self.owned_device(db, device_id, session.account_id)
            self.consume_confirmation(db, body.confirmation, session, device_id,
                                      "UNBIND_DEVICE", now)
            device.paired = False
            device.channel_generation += 1
            db.execute(update(Command).where(
                Command.device_id == device_id,
                Command.status.in_(["SENT", "RECEIVED", "EXECUTING"]),
            ).values(status="FAILED", failure_reason="DEVICE_UNBOUND", completed_at=now))
            audit(db, "DEVICE_UNBOUND", now, session.account_id, device_id)

    def device_view(self, device, now, epoch):
        report = device.reported
        fresh = (device.paired and device.server_epoch == epoch and
                 device.received_at is not None and
                 now - device.received_at < self.settings.offline_seconds)
        if not fresh:
            state = "DEVICE_UNREACHABLE" if device.server_epoch == epoch and report else "UNKNOWN"
        elif report["microphone"] == "DENIED" or report["capture"] == "PERMISSION_REQUIRED":
            state = "PERMISSION_REQUIRED"
        elif report["capture"] == "STOPPED":
            state = "STOPPED"
        elif report["capture"] == "INTERRUPTED":
            state = "CAPTURE_INTERRUPTED"
        elif (report["capture"] == "CAPTURING" and report["microphone"] == "GRANTED"
              and report["capture_session_id"] and report["frame_age_ms"] is not None
              and report["frame_age_ms"] <= 5000):
            state = "STREAMING" if report["media"] == "STREAMING" else (
                "RECONNECTING" if report["media"] == "RECONNECTING" else "MONITORING_ONLINE")
        else:
            state = "UNKNOWN"
        return {"device_id": device.id, "name": device.name, "platform": device.platform,
                "paired": device.paired, "desired_state": device.desired_state,
                "state": state, "connection": "ONLINE" if fresh else (
                    "UNREACHABLE" if device.server_epoch == epoch and report else "UNKNOWN"),
                "last_received_at": device.received_at,
                "last_report": report, "actual_is_current": fresh,
                "capture_session_id": device.capture_session_id}

    def devices(self, account_id, now, epoch):
        with self.tx() as db:
            rows = db.scalars(select(Device).where(
                Device.account_id == account_id, Device.paired.is_(True))).all()
            return [self.device_view(d, now, epoch) for d in rows]

    def apply_report(self, db, device, report, now, epoch, generation, hello=False):
        boot_id = str(report.boot_id)
        if not device.paired or device.channel_generation != generation:
            raise HTTPException(409, "设备通道已被替换或撤销")
        if report.capture == "CAPTURING" and (
            report.capture_session_id is None or report.microphone != "GRANTED"
        ):
            raise HTTPException(422, "采集中报告缺少有效会话或麦克风权限")
        if boot_id != device.boot_id:
            if not hello or db.get(DeviceBoot, (device.id, boot_id)) is not None:
                raise HTTPException(409, "旧启动周期或通道内启动标识变更")
            db.add(DeviceBoot(device_id=device.id, boot_id=boot_id))
            device.boot_id, device.report_seq = boot_id, -1
        if report.report_seq <= device.report_seq:
            raise HTTPException(409, "旧报告不能覆盖当前设备状态")
        new_session_id = str(report.capture_session_id) if report.capture_session_id else None
        if device.capture_session_id and device.capture_session_id != new_session_id:
            db.execute(update(Command).where(
                Command.device_id == device.id,
                Command.capture_session_id == device.capture_session_id,
                Command.status.in_(["SENT", "RECEIVED", "EXECUTING"]),
            ).values(status="FAILED", failure_reason="STALE_CAPTURE_SESSION", completed_at=now))
        device.report_seq = report.report_seq
        device.capture_session_id = new_session_id
        device.reported = report.model_dump(mode="json")
        device.received_at, device.server_epoch = now, epoch
        device.unreachable_notified = False

    def start_channel(self, device_id, report, now, epoch):
        with self.tx() as db:
            device = db.scalar(select(Device).where(Device.id == device_id).with_for_update())
            generation = device.channel_generation + 1
            device.channel_generation = generation
            self.apply_report(db, device, report, now, epoch, generation, hello=True)
            return generation

    def report(self, device_id, report, now, epoch, generation):
        with self.tx() as db:
            device = db.scalar(select(Device).where(Device.id == device_id).with_for_update())
            self.apply_report(db, device, report, now, epoch, generation)

    def new_command(self, session, device_id, body: NewCommand, now, epoch):
        request_digest = fingerprint({"action": body.action,
                                      "capture_session_id": str(body.capture_session_id)
                                      if body.capture_session_id else None})
        with self.tx() as db:
            locked = db.execute(update(Device).where(
                Device.id == device_id, Device.account_id == session.account_id,
                Device.paired.is_(True),
            ).values(channel_generation=Device.channel_generation))
            if locked.rowcount != 1:
                raise HTTPException(404, "设备不存在或无访问权限")
            device = self.owned_device(db, device_id, session.account_id)
            existing = db.scalar(select(Command).where(
                Command.device_id == device_id, Command.idempotency_key == body.idempotency_key))
            if existing:
                if existing.request_digest != request_digest:
                    raise HTTPException(409, "幂等标识已用于不同命令")
                return self.command_view(existing)
            if body.action in ["STOP_MONITORING", "RECOVER_CAPTURE"]:
                view = self.device_view(device, now, epoch)
                if not view["actual_is_current"]:
                    raise HTTPException(409, "设备当前状态未确认，不能排队执行音频控制")
                if (not body.capture_session_id or
                    str(body.capture_session_id) != device.capture_session_id):
                    raise HTTPException(409, "控制请求不属于当前已授权采集会话")
                if body.action == "RECOVER_CAPTURE" and (
                    device.reported["capture"] not in ["CAPTURING", "INTERRUPTED"] or
                    device.reported["microphone"] != "GRANTED"
                ):
                    raise HTTPException(409, "不能远程启动已停止或失去授权的采集")
            if body.action == "STOP_MONITORING":
                if not body.confirmed:
                    raise HTTPException(403, "停止监测需要二次确认")
                self.consume_confirmation(db, body.confirmation, session, device_id,
                                          body.action, now)
                device.desired_state = "STOPPED"
            command = Command(id=identifier(), device_id=device_id,
                              idempotency_key=body.idempotency_key,
                              request_digest=request_digest, action=body.action,
                              capture_session_id=str(body.capture_session_id)
                              if body.capture_session_id else None,
                              created_at=now, expires_at=now + self.settings.command_seconds,
                              status="SENT")
            db.add(command)
            audit(db, "COMMAND_CREATED", now, session.account_id, device_id)
            return self.command_view(command)

    def command_view(self, command):
        return {"command_id": command.id, "device_id": command.device_id,
                "action": command.action, "capture_session_id": command.capture_session_id,
                "created_at": command.created_at, "expires_at": command.expires_at,
                "status": command.status, "failure_reason": command.failure_reason,
                "result": command.result, "late_result": command.late_result,
                "completed_at": command.completed_at}

    def command(self, account_id, command_id):
        with self.tx() as db:
            command = db.get(Command, command_id)
            if command is None:
                raise HTTPException(404, "命令不存在")
            self.owned_device(db, command.device_id, account_id)
            return self.command_view(command)

    def pending(self, device_id, generation):
        with self.tx() as db:
            device = db.get(Device, device_id)
            if not device.paired or device.channel_generation != generation:
                raise HTTPException(409, "设备通道已失效")
            rows = db.scalars(select(Command).where(
                Command.device_id == device_id, Command.status == "SENT",
            ).order_by(Command.created_at).limit(100)).all()
            return [self.command_view(c) for c in rows]

    def acknowledge(self, device_id, ack: CommandAck, now, epoch, generation):
        payload = ack.model_dump(mode="json")
        with self.tx() as db:
            command = db.scalar(select(Command).where(Command.id == str(ack.command_id)).with_for_update())
            device = db.get(Device, device_id)
            if command is None or command.device_id != device_id:
                raise HTTPException(404, "命令不属于此设备")
            if not device.paired or device.channel_generation != generation:
                raise HTTPException(409, "设备通道已失效")
            if command.status in ["SUCCEEDED", "FAILED"]:
                if command.result != payload:
                    raise HTTPException(409, "终态结果不能被覆盖")
                return self.command_view(command)
            if ack.status == "FAILED" and not ack.failure_reason:
                raise HTTPException(422, "失败结果必须包含原因")
            if ack.status == "SUCCEEDED" and command.action == "STOP_MONITORING":
                if (ack.report is None or ack.report.capture != "STOPPED" or
                    str(ack.report.capture_session_id) != command.capture_session_id):
                    raise HTTPException(422, "停止成功需要对应会话的实际停止报告")
            if command.status == "TIMED_OUT" or now >= command.expires_at:
                command.status = "TIMED_OUT"
                if ack.status not in ["SUCCEEDED", "FAILED"]:
                    raise HTTPException(409, "过期命令不能开始或继续执行")
                if command.late_result and command.late_result != payload:
                    raise HTTPException(409, "迟到结果不能被覆盖")
                command.late_result, command.completed_at = payload, now
            else:
                allowed = {"SENT": {"RECEIVED"}, "RECEIVED": {"EXECUTING", "FAILED"},
                           "EXECUTING": {"SUCCEEDED", "FAILED"}}
                if ack.status != command.status and ack.status not in allowed.get(command.status, set()):
                    raise HTTPException(409, "命令反馈顺序无效")
                command.status = ack.status
                if ack.status in ["SUCCEEDED", "FAILED"]:
                    command.result, command.completed_at = payload, now
                    command.failure_reason = ack.failure_reason
            if ack.report is not None:
                self.apply_report(db, device, ack.report, now, epoch, generation)
            return self.command_view(command)

    def sweep(self, now, epoch):
        with self.tx() as db:
            db.execute(update(Command).where(
                Command.expires_at <= now,
                Command.status.in_(["SENT", "RECEIVED", "EXECUTING"]),
            ).values(status="TIMED_OUT"))
            rows = db.scalars(select(Device).where(
                Device.paired.is_(True), Device.server_epoch == epoch,
                Device.received_at <= now - self.settings.offline_seconds,
                Device.unreachable_notified.is_(False),
            )).all()
            for device in rows:
                db.add(Event(id=identifier(), device_id=device.id, occurred_at=now,
                             kind="DEVICE_UNREACHABLE", data={
                                 "last_received_at": device.received_at,
                                 "last_report": device.reported,
                                 "notification": "IN_APP_ONLY",
                             }, false_positive=False))
                device.unreachable_notified = True
