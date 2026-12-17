"""同源主控只提供正式入口及必要静态文件，不包含演示或收信盒。"""
from pathlib import Path

from fastapi import FastAPI
from fastapi.responses import FileResponse

from .auth.security import Sender, Settings
from .main import create_app

WEB = Path(__file__).resolve().parents[2] / "web"


def create_controller(settings: Settings | None = None, *, sender: Sender | None = None) -> FastAPI:
    app = create_app(settings, sender=sender)
    headers = {
        "Content-Security-Policy": (
            "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
            "connect-src 'self'; media-src 'self' blob:; frame-ancestors 'none'; "
            "object-src 'none'; base-uri 'none'; form-action 'none'"
        ),
        "Referrer-Policy": "no-referrer",
        "Permissions-Policy": "microphone=(self), camera=()",
    }

    @app.get("/", include_in_schema=False)
    def home():
        return FileResponse(WEB / "controller.html", media_type="text/html", headers=headers)

    @app.get("/build/controller.js", include_in_schema=False)
    def script():
        return FileResponse(WEB / "build/controller.js", media_type="text/javascript")

    @app.get("/build/controller.css", include_in_schema=False)
    def style():
        return FileResponse(WEB / "build/controller.css", media_type="text/css")

    @app.get("/build/capture.js", include_in_schema=False)
    def microphone():
        return FileResponse(WEB / "src/controller/capture.js", media_type="text/javascript")

    return app


if __name__ == "__main__":
    import uvicorn

    # 票据和转发名额由同一事件循环管理。仅由受信的同源私网代理接入。
    uvicorn.run(create_controller(), host="127.0.0.1", port=8765, workers=1, proxy_headers=False,
                access_log=False, ws="websockets-sansio", ws_max_size=4096,
                ws_per_message_deflate=False, loop="asyncio:SelectorEventLoop")
