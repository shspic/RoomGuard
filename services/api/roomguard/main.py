import asyncio
from contextlib import asynccontextmanager, suppress
import hmac
import json
import time
from uuid import UUID

from fastapi import Depends, FastAPI, HTTPException, Request, Response, WebSocket
from fastapi.exceptions import RequestValidationError
from fastapi.openapi.utils import get_openapi
from fastapi.responses import JSONResponse
from pydantic import ValidationError
from sqlalchemy import delete, select
from starlette.websockets import WebSocketDisconnect

from .config import Settings
from .models import Account, Audit, Event, UserSession
from .schemas import (
    CommandAck, ConfirmAction, DeviceHello, FalsePositive, Login,
    NewCommand, PairDevice, ReportMessage, SoundEvent, Unbind,
)
from .store import Store, audit, digest, identifier
from .audio import install_audio


class BodyLimit:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        chunks, size = [], 0
        while True:
            message = await receive()
            if message["type"] == "http.disconnect":
                return
            data = message.get("body", b"")
            size += len(data)
            if size > 32768:
                return await JSONResponse({"detail": "请求正文超过限制"}, 413)(scope, receive, send)
            chunks.append(data)
            if not message.get("more_body", False):
                break
        buffered = {"type": "http.request", "body": b"".join(chunks), "more_body": False}

        async def limited_receive():
            nonlocal buffered
            if buffered is not None:
                result, buffered = buffered, None
                return result
            return await receive()

        await self.app(scope, limited_receive, send)


def create_app(settings: Settings | None = None, clock=time.time) -> FastAPI:
    settings = settings or Settings.from_env()
    store = Store(settings, initialize=not settings.production)
    epoch = identifier()

    async def health_worker():
        while True:
            store.sweep(clock(), epoch)
            await asyncio.sleep(5)

    @asynccontextmanager
    async def lifespan(_):
        worker = asyncio.create_task(health_worker())
        try:
            yield
        finally:
            worker.cancel()
            with suppress(asyncio.CancelledError):
                await worker
            store.engine.dispose()

    app = FastAPI(title="RoomGuard 业务服务", version="0.1.0", lifespan=lifespan,
                  docs_url=None if settings.production else "/docs")
    app.state.store, app.state.clock, app.state.epoch = store, clock, epoch
    app.add_middleware(BodyLimit)

    @app.exception_handler(RequestValidationError)
    async def validation_error(_, error):
        return JSONResponse({"detail": [{"loc": item["loc"], "type": item["type"],
                                         "msg": item["msg"]} for item in error.errors()]},
                            status_code=422)

    def origin_allowed(connection, required=False):
        origin = connection.headers.get("origin")
        if (required and origin is None) or (origin is not None and origin not in settings.trusted_origins):
            raise HTTPException(403, "请求来源不受信任")

    def bearer(connection):
        value = connection.headers.get("authorization", "")
        if not value.startswith("Bearer ") or not value[7:]:
            raise HTTPException(401, "需要有效授权")
        return value[7:]

    def authenticate(connection, unsafe=False):
        header = connection.headers.get("authorization")
        is_cookie = header is None
        token = connection.cookies.get("rg_session") if is_cookie else bearer(connection)
        if token is None:
            raise HTTPException(401, "请先登录")
        session = store.user_session(token, clock())
        if session.kind != ("browser" if is_cookie else "mobile"):
            raise HTTPException(401, "凭据用途不匹配")
        if is_cookie and unsafe:
            origin_allowed(connection, required=True)
            csrf = connection.headers.get("x-csrf-token", "")
            if not hmac.compare_digest(session.csrf_digest, digest(csrf)):
                raise HTTPException(403, "请求缺少有效安全确认")
        return session

    def user(request: Request):
        return authenticate(request, request.method not in ["GET", "HEAD", "OPTIONS"])

    def device(request: Request):
        return store.device_identity(bearer(request))

    @app.middleware("http")
    async def safety_headers(request, call_next):
        if settings.personal_https and request.url.scheme != 'https' and request.url.path != '/health':
            return JSONResponse({'detail': '请使用私网 HTTPS 地址'}, status_code=400)
        length = request.headers.get("content-length")
        if length:
            try:
                if int(length) > 32768 or int(length) < 0:
                    return JSONResponse({"detail": "请求正文超过限制"}, status_code=413)
            except ValueError:
                return JSONResponse({"detail": "请求长度无效"}, status_code=400)
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        return response

    @app.get("/health")
    def health():
        with store.tx() as db:
            db.execute(select(1))
        return {"status": "ok", "service": "roomguard-api", "version": "0.1.0"}

    @app.post("/v1/auth/login")
    def login(body: Login, request: Request, response: Response):
        origin_allowed(request, required=body.client == "browser")
        host = request.client.host if request.client else "unknown"
        now = clock()
        store.rate_limit("login-ip:" + host, now, limit=15)
        store.rate_limit("login-user:" + body.username.strip().casefold(), now)
        token, csrf, account_id = store.login(body.username, body.password, body.client, now)
        if body.client == "browser":
            response.set_cookie("rg_session", token, httponly=True, secure=settings.production or settings.personal_https,
                                samesite="strict", max_age=settings.session_seconds, path="/")
            response.set_cookie("rg_csrf", csrf, httponly=False, secure=settings.production or settings.personal_https,
                                samesite="strict", max_age=settings.session_seconds, path="/")
            return {"account_id": account_id, "csrf_token": csrf}
        return {"account_id": account_id, "access_token": token, "token_type": "Bearer"}

    @app.get("/v1/auth/session")
    def current_session(request: Request, session=Depends(user)):
        with store.tx() as db:
            account = db.get(Account, session.account_id)
        result = {"account_id": session.account_id, "username": account.username,
                  "expires_at": session.expires_at}
        if session.kind == "browser":
            csrf = request.cookies.get("rg_csrf", "")
            if not hmac.compare_digest(session.csrf_digest, digest(csrf)):
                raise HTTPException(403, "浏览器安全会话不完整，请重新登录")
            result["csrf_token"] = csrf
        return result

    @app.post("/v1/auth/logout", status_code=204)
    def logout(response: Response, session=Depends(user)):
        with store.tx() as db:
            db.execute(delete(UserSession).where(UserSession.digest == session.digest))
            audit(db, "LOGOUT", clock(), session.account_id)
        response.delete_cookie("rg_session", path="/", secure=settings.production or settings.personal_https, samesite="strict")
        response.delete_cookie("rg_csrf", path="/", secure=settings.production or settings.personal_https, samesite="strict")

    @app.post("/v1/pairings", status_code=201)
    def new_pairing(session=Depends(user)):
        store.rate_limit("pairing:" + session.account_id, clock(), limit=10, window=60)
        return {"code": store.create_pairing(session.account_id, clock()),
                "expires_at": clock() + settings.pairing_seconds,
                "requires_local_confirmation": True}

    @app.post("/v1/devices/pair", status_code=201)
    def pair(body: PairDevice, session=Depends(user)):
        store.rate_limit("pair-attempt:" + session.account_id, clock(), limit=10, window=60)
        return store.pair_device(session.account_id, body, clock())

    @app.get("/v1/devices")
    def devices(session=Depends(user)):
        store.sweep(clock(), epoch)
        return {"devices": store.devices(session.account_id, clock(), epoch)}

    @app.post("/v1/auth/confirmations", status_code=201)
    def confirmation(body: ConfirmAction, session=Depends(user)):
        store.rate_limit("confirm:" + session.account_id, clock())
        return {"confirmation": store.confirm(session, body, clock()),
                "expires_at": clock() + settings.confirmation_seconds}

    @app.post("/v1/devices/{device_id}/unbind", status_code=204)
    def unbind(device_id: UUID, body: Unbind, session=Depends(user)):
        store.unbind(session, str(device_id), body, clock())

    @app.post("/v1/devices/{device_id}/commands", status_code=201)
    def command(device_id: UUID, body: NewCommand, session=Depends(user)):
        store.rate_limit("commands:" + session.account_id, clock(), limit=120, window=60)
        store.sweep(clock(), epoch)
        return store.new_command(session, str(device_id), body, clock(), epoch)

    @app.get("/v1/commands/{command_id}")
    def get_command(command_id: UUID, session=Depends(user)):
        store.sweep(clock(), epoch)
        return store.command(session.account_id, str(command_id))

    @app.post("/v1/device/events", status_code=201)
    def sound_event(body: SoundEvent, device_id=Depends(device)):
        if body.occurred_at > clock() + 300:
            raise HTTPException(422, "事件时间超出允许的时钟偏差")
        return store.put_event(device_id, body)

    @app.get("/v1/events")
    def events(session=Depends(user)):
        store.sweep(clock(), epoch)
        with store.tx() as db:
            from .models import Device
            rows = db.scalars(select(Event).join(Device).where(
                Device.account_id == session.account_id, Device.paired.is_(True),
            ).order_by(Event.occurred_at.desc()).limit(100)).all()
            return {"events": [{"event_id": e.id, "device_id": e.device_id,
                                "occurred_at": e.occurred_at, "kind": e.kind,
                                "data": e.data, "false_positive": e.false_positive}
                               for e in rows]}

    @app.patch("/v1/events/{event_id}")
    def false_positive(event_id: UUID, body: FalsePositive, session=Depends(user)):
        with store.tx() as db:
            row = db.get(Event, str(event_id))
            if row is None:
                raise HTTPException(404, "事件不存在")
            store.owned_device(db, row.device_id, session.account_id)
            row.false_positive = body.false_positive
        return {"event_id": str(event_id), "false_positive": body.false_positive}

    @app.get("/v1/security-events")
    def security_events(session=Depends(user)):
        with store.tx() as db:
            rows = db.scalars(select(Audit).where(Audit.account_id == session.account_id)
                              .order_by(Audit.created_at.desc()).limit(100)).all()
            return {"events": [{"kind": row.kind, "device_id": row.device_id,
                                "created_at": row.created_at} for row in rows]}

    async def receive_message(socket, timeout=5):
        text = await asyncio.wait_for(socket.receive_text(), timeout=timeout)
        if len(text.encode("utf-8")) > 32768:
            raise HTTPException(413, "设备消息超过限制")
        message = json.loads(text)
        if not isinstance(message, dict):
            raise HTTPException(422, "设备消息必须为对象")
        return message

    @app.websocket("/v1/device-channel")
    async def device_channel(socket: WebSocket):
        try:
            token = bearer(socket)
            device_id = store.device_identity(token)
        except HTTPException:
            await socket.close(code=1008)
            return
        await socket.accept()
        try:
            hello = DeviceHello.model_validate(await receive_message(socket))
            generation = store.start_channel(device_id, hello.report, clock(), epoch)
            await socket.send_json({"type": "ready", "device_id": device_id,
                                    "heartbeat_seconds": 15, "offline_seconds": settings.offline_seconds})
            delivered = set()
            while True:
                store.device_identity(token)
                store.sweep(clock(), epoch)
                pending = store.pending(device_id, generation)
                delivered.intersection_update(item["command_id"] for item in pending)
                for item in pending:
                    if item["command_id"] not in delivered:
                        await socket.send_json({"type": "command", **item})
                        delivered.add(item["command_id"])
                try:
                    payload = await receive_message(socket, timeout=1)
                except asyncio.TimeoutError:
                    continue
                try:
                    if payload.get("type") == "report":
                        body = ReportMessage.model_validate(payload)
                        store.report(device_id, body.report, clock(), epoch, generation)
                        await socket.send_json({"type": "report_accepted", "report_seq": body.report.report_seq})
                    elif payload.get("type") == "ack":
                        body = CommandAck.model_validate(payload)
                        result = store.acknowledge(device_id, body, clock(), epoch, generation)
                        await socket.send_json({"type": "ack_accepted", **result})
                    else:
                        raise HTTPException(422, "未知设备消息类型")
                except (HTTPException, ValidationError) as error:
                    await socket.send_json({"type": "error", "status": error.status_code
                                            if isinstance(error, HTTPException) else 422,
                                            "detail": error.detail if isinstance(error, HTTPException)
                                            else "设备消息格式无效"})
        except (HTTPException, ValidationError, ValueError, asyncio.TimeoutError):
            with suppress(WebSocketDisconnect, RuntimeError):
                await socket.close(code=1008)
        except WebSocketDisconnect:
            pass

    @app.websocket("/v1/controller-channel")
    async def controller_channel(socket: WebSocket):
        try:
            session = authenticate(socket)
            if session.kind == "browser":
                origin_allowed(socket, required=True)
            await socket.accept()
            if session.kind == "browser":
                hello = await receive_message(socket)
                csrf = hello.get("csrf_token")
                if not isinstance(csrf, str) or not hmac.compare_digest(session.csrf_digest, digest(csrf)):
                    raise HTTPException(403, "主控通道安全确认无效")
            while True:
                authenticate(socket)
                store.sweep(clock(), epoch)
                await socket.send_json({"type": "devices", "devices": store.devices(
                    session.account_id, clock(), epoch)})
                await asyncio.sleep(2)
        except (HTTPException, ValueError, asyncio.TimeoutError):
            with suppress(WebSocketDisconnect, RuntimeError):
                await socket.close(code=1008)
        except WebSocketDisconnect:
            pass

    install_audio(app, store, clock, epoch, authenticate, bearer, origin_allowed, receive_message)

    def contract():
        if app.openapi_schema:
            return app.openapi_schema
        schema = get_openapi(title=app.title, version=app.version, routes=app.routes)
        schema.setdefault("components", {})["securitySchemes"] = {
            "MobileSession": {"type": "http", "scheme": "bearer", "bearerFormat": "Opaque session"},
            "BrowserSession": {"type": "apiKey", "in": "cookie", "name": "rg_session"},
            "DeviceCredential": {"type": "http", "scheme": "bearer", "bearerFormat": "Device credential"},
        }
        for path, methods in schema["paths"].items():
            for operation in methods.values():
                if path == "/v1/device/events":
                    operation["security"] = [{"DeviceCredential": []}]
                elif path not in ["/health", "/v1/auth/login"]:
                    operation["security"] = [{"MobileSession": []}, {"BrowserSession": []}]
        app.openapi_schema = schema
        return schema

    app.openapi = contract
    from pathlib import Path
    from fastapi.staticfiles import StaticFiles
    web = Path(__file__).resolve().parents[3] / 'apps' / 'web' / 'dist'
    if web.is_dir():
        app.mount('/', StaticFiles(directory=web, html=True), name='web')
    return app
