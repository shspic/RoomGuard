"""仅回环测试服务，账户与音源均为明确标注的合成样本。"""
import asyncio
from contextlib import asynccontextmanager, suppress
import math
from pathlib import Path
import struct
import time
from uuid import uuid4

from roomguard.config import Settings
from roomguard.main import create_app
from roomguard.schemas import PairDevice
from roomguard.models import Account
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
import websockets

PORT = 18130
database = Path('.cache/audio-browser-R001.db').resolve()
app = create_app(Settings(database_url='sqlite:///' + database.as_posix(), trusted_origins=(
    'http://127.0.0.1:18130', 'http://127.0.0.1:15173',)))
store = app.state.store
try:
    account = store.create_account('synthetic-audio', 'synthetic-audio-password-025')
except IntegrityError:
    with store.tx() as db: account = db.scalar(select(Account).where(Account.username == 'synthetic-audio')).id

# Recovery checks switch accounts; prepare this synthetic account on a fresh DB too.
try:
    store.create_account('synthetic-second', 'synthetic-second-password-025')
except IntegrityError:
    with store.tx() as db:
        assert db.scalar(select(Account).where(Account.username == 'synthetic-second')) is not None

async def publish(name, frequency):
    code = store.create_pairing(account, time.time())
    device = store.pair_device(account, PairDevice(code=code, name=name, platform='android', locally_confirmed=True), time.time())
    boot, capture = str(uuid4()), str(uuid4())
    async with websockets.connect('ws://127.0.0.1:' + str(PORT) + '/v1/audio/source',
        additional_headers={'Authorization': 'Bearer ' + device['device_token']}) as socket:
        def report(seq):
            return {'boot_id': boot, 'capture_session_id': capture, 'report_seq': seq,
                'capture': 'CAPTURING', 'storage': 'DISABLED', 'media': 'STREAMING', 'microphone': 'GRANTED',
                'network': 'ONLINE', 'frame_age_ms': 0, 'write_age_ms': None, 'observed_at': time.time(), 'error': None}
        import json
        await socket.send(json.dumps({'type': 'source', 'format': 'pcm_s16le_16000_mono', 'report': report(0)}))
        await socket.recv()
        sequence, report_seq = 0, 0
        async def sender():
            nonlocal sequence, report_seq
            while True:
                samples = [int(5000 * math.sin(2 * math.pi * frequency * (i + sequence * 320) / 16000)) for i in range(320)]
                await socket.send(struct.pack('!4sIQ', b'RG01', sequence, int(time.time() * 1000)) + struct.pack('<320h', *samples))
                sequence += 1
                if sequence % 500 == 0:
                    report_seq += 1
                    await socket.send(json.dumps({'type': 'report', 'report': report(report_seq)}))
                await asyncio.sleep(0.02)
        async def receiver():
            async for _ in socket: pass
        await asyncio.gather(sender(), receiver())

original_lifespan = app.router.lifespan_context
@asynccontextmanager
async def lifespan(app):
    async def begin(name, frequency):
        await asyncio.sleep(1)
        await publish(name, frequency)
    async with original_lifespan(app):
        tasks = [asyncio.create_task(begin('合成音源 A（440Hz，非真实麦克风）', 440)),
                 asyncio.create_task(begin('合成音源 B（660Hz，非真实麦克风）', 660))]
        try: yield
        finally:
            for task in tasks: task.cancel()
            for task in tasks:
                with suppress(asyncio.CancelledError): await task
app.router.lifespan_context = lifespan
