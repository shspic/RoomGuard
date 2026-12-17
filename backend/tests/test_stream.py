"""联调真实 Dart 传输端和 Windows 浏览器。只使用本轮临时凭据与合成音频。"""
import json
import math
import os
import struct
import subprocess
import tempfile
import threading
import wave
from contextlib import ExitStack
from pathlib import Path
from uuid import uuid4

import pytest

from test_connected import ROOT, send
from test_media import media_lab


def drive_media(lab, out, mode):
    account = lab.register()
    info = {"origin": lab.origin, **account}
    with ExitStack() as stack:
        tone = stack.enter_context(tempfile.NamedTemporaryFile(suffix=".wav", delete_on_close=False))
        with wave.open(tone, "wb") as audio:
            audio.setparams((1, 2, 48000, 0, "NONE", ""))
            samples = [int(16500*math.sin(2*math.pi*719*n/48000)) for n in range(48000)]
            audio.writeframes(struct.pack("<48000h", *samples)*8)
        tone.flush()
        pipe = dict(stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")

        def launch(cmd):
            p = stack.enter_context(subprocess.Popen(cmd, **pipe))
            timer = threading.Timer(120, p.terminate)
            timer.daemon = True
            timer.start()
            def finish():
                if p.poll() is None:
                    p.stdin.close()
                    try:
                        p.wait(timeout=8)
                    except subprocess.TimeoutExpired:
                        p.terminate()
                timer.cancel()
            stack.callback(finish)
            return p

        if mode != "archive":
            print("正在核对 Dart 登录、配对和发布握手", flush=True)
            phone = launch(["dart", str(ROOT / "mobile/tool/check_publisher.dart")])
            send(phone, {**info, "action": "init", "pem": lab.pem, "ids": [str(uuid4()), str(uuid4())]})
            result = phone.stdout.readline().strip()
            if result != "ok":
                pytest.fail("手机准备失败 " + result[:110])
            print("Dart 客户端两台合成音源已授权，零收听端不读取输入")
        browser = launch(["node", str(Path(__file__).with_name("stream.cjs"))])
        send(browser, {**info, "out": str(out), "tone": tone.name, "pin": lab.pin, "mode": mode})
        while True:
            step = browser.stdout.readline().strip()
            if step in ("gap", "quiet", "normal", "hold", "stats", "outage"):
                send(phone, {"action": step})
                result = phone.stdout.readline().strip()
                if step == "stats":
                    print("合成手机帧序号与发送状态", json.loads(result))
                elif result != "ok":
                    pytest.fail("合成音频控制失败")
                send(browser, {"ok": True})
            elif step.startswith("check "):
                print(step)
            elif step == "done":
                assert browser.wait(timeout=12) == 0
                break
            else:
                pytest.fail("浏览器联调中断 " + step[:200])
        if mode != "archive":
            send(phone, {"action": "end"})
            assert phone.wait(timeout=12) == 0


@pytest.mark.skipif(not os.environ.get("ROOMGUARD_MEDIA_OUT"), reason="需本地 Chrome、Dart 与合成通道")
def test_browser_media(media_lab):
    base = ROOT / "DocuN/evidence/S013"
    out = base / os.environ["ROOMGUARD_MEDIA_OUT"]
    assert out.resolve().parent == base.resolve()
    out.mkdir(parents=True, exist_ok=False)
    drive_media(media_lab, out, os.environ.get("ROOMGUARD_MEDIA_TEST", "full"))
