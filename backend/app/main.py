"""RoomGuard 服务工厂。默认没有外部发送通道。"""

import asyncio
import secrets
from contextlib import asynccontextmanager
from uuid import uuid4

import psycopg
from fastapi import FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from psycopg_pool import TooManyRequests

from . import commands, health, review
from .analysis import router as analysis_router
from .auth import admin, routes
from .auth.delivery import Delivery
from .auth.schemas import ErrorBody
from .auth.security import COOKIE, HASHER, DeliveryUnavailable, Rejected, Sender, Settings
from .configure_delivery import load_delivery
from .database import check_schema, database_url, make_pool
from .devices import routes as devices
from .media import Hub, router as media_router


def failure(request: Request, status: int, code: str, message: str) -> JSONResponse:
    return JSONResponse({"code": code, "message": message, "request_id": request.state.request_id},
                        status_code=status)


def create_app(settings: Settings | None = None, *, sender: Sender | None = None) -> FastAPI:
    cfg = settings or Settings.from_env(database_url())
    if settings is None and sender is None:
        sender = load_delivery(cfg.origin)

    @asynccontextmanager
    async def lifespan(app: FastAPI):
        pool = make_pool(cfg.url)
        try:
            pool.open(wait=True, timeout=10)
            with pool.connection() as db:
                check_schema(db)
            app.state.pool = pool
            app.state.dummy_hash = HASHER.hash(secrets.token_urlsafe(32))
            app.state.exchanges = review.Exchanges()
            timer = asyncio.create_task(health.watch(pool, app.state.exchanges))
            try:
                yield
            finally:
                timer.cancel()
                await asyncio.gather(timer, return_exceptions=True)
        finally:
            pool.close()

    app = FastAPI(title="RoomGuard", version="0.1.0", lifespan=lifespan,
                  docs_url=None, redoc_url=None)
    app.state.settings = cfg
    app.state.sender = sender
    app.state.hub = Hub()

    @app.middleware("http")
    async def protect(request: Request, call_next):
        request.state.request_id = uuid4().hex
        origin = request.headers.get("origin")
        cookie_write = COOKIE in request.cookies and request.method not in {"GET", "HEAD"}
        if (origin is not None or cookie_write) and origin != cfg.origin:
            response = failure(request, 403, "invalid_origin", "不接受该请求来源")
        elif request.url.query and request.method not in {"GET", "HEAD"}:
            response = failure(request, 422, "invalid_request", "写入参数仅接受请求正文")
        else:
            response = await call_next(request)
        response.headers["Cache-Control"] = "no-store"
        response.headers["X-Request-ID"] = request.state.request_id
        response.headers["X-Content-Type-Options"] = "nosniff"
        return response

    @app.exception_handler(Rejected)
    async def rejected(request: Request, exc: Rejected):
        return failure(request, exc.status, exc.code, exc.message)

    @app.exception_handler(RequestValidationError)
    async def invalid_body(request: Request, exc: RequestValidationError):
        # 框架默认错误可能携带密码或验证码原值。
        return failure(request, 422, "invalid_request", "请检查输入字段、登录方式和格式")

    @app.exception_handler(DeliveryUnavailable)
    async def unavailable(request: Request, exc: DeliveryUnavailable):
        return failure(request, 503, "channel_unavailable", "验证码通道未配置或暂不可用")

    @app.exception_handler(psycopg.Error)
    @app.exception_handler(TooManyRequests)
    async def storage_error(request: Request, exc: Exception):
        return failure(request, 503, "storage_unavailable", "账号存储暂不可用")

    @app.get("/health/ready", tags=["环境"])
    def ready():
        with app.state.pool.connection() as db:
            db.execute("SELECT 1")
        if isinstance(sender, Delivery):
            channels = sender.status
            if set(channels.values()) == {"unconfigured"}:
                return {"database": "ready", "delivery": "unconfigured"}
            configured = list(channels.values()).count("configured")
            return {"database": "ready", "delivery": ("unavailable", "partial", "configured")[configured],
                    "channels": channels}
        return {"database": "ready", "delivery": "configured" if sender else "unconfigured"}

    errors = {status: {"model": ErrorBody} for status in (401, 403, 404, 409, 422, 429, 503)}
    app.include_router(routes.router, prefix="/api/v1", responses=errors)
    app.include_router(admin.router, prefix="/api/v1", responses=errors)
    app.include_router(devices.router, prefix="/api/v1", responses=errors)
    app.include_router(media_router, responses=errors)
    app.include_router(health.router, responses=errors)
    app.include_router(commands.router, responses=errors)
    app.include_router(analysis_router, responses=errors)
    app.include_router(review.router, responses=errors)
    return app
