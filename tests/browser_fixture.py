"""仅供浏览器集成检查的合成设备服务，不用于产品启动。"""
import asyncio
from contextlib import asynccontextmanager, suppress
from pathlib import Path
import time
from uuid import uuid4

from roomguard.config import Settings
from roomguard.main import create_app
from roomguard.schemas import DeviceReport, PairDevice


def create_fixture():
    database = Path(".cache") / ("browser-" + uuid4().hex + ".db")
    app = create_app(Settings(database_url="sqlite:///" + database.as_posix()))
    store = app.state.store
    account_id = store.create_account("browser-test", "synthetic-browser-password-1")
    code = store.create_pairing(account_id, time.time())
    device = store.pair_device(account_id, PairDevice(
        code=code, name="合成浏览器测试手机", platform="android", locally_confirmed=True), time.time())
    report = DeviceReport(boot_id=uuid4(), capture_session_id=uuid4(), report_seq=0,
                         capture="CAPTURING", storage="WRITING", media="IDLE",
                         microphone="GRANTED", network="ONLINE", frame_age_ms=20,
                         write_age_ms=20, observed_at=time.time())
    generation = store.start_channel(device["device_id"], report, time.time(), app.state.epoch)
    original = app.router.lifespan_context

    async def synthetic_reports():
        while True:
            await asyncio.sleep(10)
            report.report_seq += 1
            report.observed_at = time.time()
            try:
                store.report(device["device_id"], report, time.time(), app.state.epoch, generation)
            except Exception:
                return

    @asynccontextmanager
    async def lifespan(application):
        async with original(application):
            worker = asyncio.create_task(synthetic_reports())
            try:
                yield
            finally:
                worker.cancel()
                with suppress(asyncio.CancelledError):
                    await worker

    app.router.lifespan_context = lifespan
    return app
