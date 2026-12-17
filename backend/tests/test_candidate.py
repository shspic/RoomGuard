"""候选版联调。测试身份、回环 TLS 和合成音频均只存活于当轮。"""
import io
import json
import os
import struct
import subprocess
import threading
from time import monotonic
import wave
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from websockets.exceptions import ConnectionClosed
from websockets.sync.client import connect

from test_connected import ROOT, send
from test_devices import report
from test_media import media_lab, closed, packet


def sound():
    buf = io.BytesIO()
    with wave.open(buf, "wb") as stream:
        stream.setparams((1, 2, 16000, 0, "NONE", ""))
        stream.writeframes(struct.pack("<2h", 500, -500)*800)
    return buf.getvalue()


def allow(phone, base, key, item):
    path = base+"/reviews/"+item["id"]
    headers = {"X-RoomGuard-Device-Key": key, "Content-Type": "application/octet-stream"}
    for offset in (0, 300):
        clip = str(uuid4())
        part = path+"/parts/"+clip
        start = item["start_ms"]+offset
        assert phone.post(part+"/"+str(start), headers=headers, content=sound()).status_code == 200
    assert phone.post(path+"/finish", json={"device_key": key}).status_code == 200


def test_phone_consent_and_original_requester(media_lab):
    lab = media_lab
    who = lab.register()
    phone, base, proof = lab.phone(who)
    web = lab.login(who)
    second = lab.login(who)
    path = base+"/reviews"
    window = dict(start_ms=1000, end_ms=1500, confirm=True)
    assert phone.post(path, json=window).status_code == 403
    assert web.post(path, json={**window, "confirm": False}).status_code == 422
    assert web.post(path, json={**window, "end_ms": 3601001}).status_code == 422
    item = web.post(path, json=window).json()
    route = path+"/"+item["id"]
    assert lab.login(lab.register()).get(route).status_code == 404
    assert second.get(route).status_code == 404
    key = proof["device_key"]
    assert phone.post(path+"/inbox", json={"device_key": key}).json()["items"] == [item]
    part = route+"/parts/"+str(uuid4())
    assert phone.post(part+"/1450", headers={"X-RoomGuard-Device-Key": key}, content=sound()).status_code == 403
    assert web.get(part).status_code == 404
    allow(phone, base, key, item)
    clips = web.get(route).json()["clips"]
    assert len(clips) == 2 and clips[1]["start_ms"]-clips[0]["start_ms"] == 300
    for clip in clips:
        part = route+"/parts/"+clip["id"]
        assert second.get(part).status_code == 404
        assert web.get(part).content == sound()
    assert web.delete(route).status_code == 200 and web.get(part).status_code == 404
    item = web.post(path, json=window).json()
    box = lab.app.state.exchanges
    with box.lock:
        next(iter(box.items.values())).expires = 0
    assert web.get(path+"/"+item["id"]).status_code == 404
    print("取件限定原账号与原申请会话、原机逐次许可、裁剪上界、两段中间缺口、撤销及到期通过")


def test_mobile_controller_and_diagnosis(media_lab):
    lab = media_lab
    who = lab.register()
    phone, base, proof = lab.phone(who)
    ctl = lab.login(who, "mobile")
    pairs = "/api/v1/devices/pairings"
    offer = ctl.post(pairs, json={"name": "合成主控", "role": "controller", "platform": "ios"}).json()
    device = ctl.post(pairs+"/"+offer["pairing_id"]+"/confirm", json={"proof": offer["proof"], "confirm": True}).json()
    source = lab.publish(phone, base, proof)
    grant = ctl.post(base+"/listeners", json={}).json()
    listener = lab.start(ctl, grant["ticket"], web=False)
    audio = packet(1, 0)
    source.send(audio)
    assert listener.recv(timeout=3) == audio
    at = datetime.now(UTC).isoformat()
    playback = {"at": at, "stream": grant["stream"], "state": "interrupted", "received_at": at}
    assert ctl.post(base+"/playback", json={**playback, "state": "playing"}).status_code == 422
    assert ctl.post(base+"/playback", json=playback).status_code == 200
    heartbeat = phone.post(base+"/reports", json=report(proof)).json()
    answer = ctl.post(base+"/diagnosis", json={"question": "为什么听不到"}).json()
    facts = {f["source"]: f for f in answer["facts"]}
    assert datetime.fromisoformat(facts["device"]["at"]) == datetime.fromisoformat(heartbeat["received_at"])
    assert facts["device"]["writing"] == "writing"
    assert facts["player"]["state"] == "interrupted" and datetime.fromisoformat(facts["player"]["at"]) == datetime.fromisoformat(at)
    assert ctl.post("/api/v1/devices/"+device["device_id"]+"/unbind",
                    json={"confirm": True, "device_key": device["device_key"]}).status_code == 204
    closed(listener, (4401, 4409))
    print("移动主控协议实连，静音帧、播放中断与写入各自时间、解绑断流通过。无手机硬件")


def test_browser_candidate(media_lab):
    lab = media_lab
    who = lab.register()
    phone, base, proof = lab.phone(who)
    assert phone.post(base+"/reports", json=report(proof, session=str(uuid4()), share_allowed=True)).status_code == 200
    grant = phone.post(base+"/publishers", json=proof).json()
    folder = os.getenv("ROOMGUARD_CANDIDATE_OUT", str(uuid4()))
    assert folder.replace("-", "").isalnum()
    out = ROOT/"DocuN/evidence/ROUND-002"/folder
    out.mkdir(parents=True)
    with connect("wss"+lab.origin[5:]+"/ws/v1/rtc", ssl=lab.trust, proxy=None, close_timeout=1,
                 additional_headers={"Authorization": phone.headers["Authorization"]}) as signal, \
            subprocess.Popen(["node", str(Path(__file__).with_name("candidate.cjs"))],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8") as browser:
        signal.send(grant["ticket"])
        assert json.loads(signal.recv(timeout=3))["type"] == "ready"

        def next_signal(kind):
            for _ in range(15):
                msg = json.loads(signal.recv(timeout=3))
                if msg["type"] == kind:
                    return msg
            raise AssertionError("协商超时 "+kind)

        timer = threading.Timer(90, browser.terminate)
        timer.start()
        try:
            send(browser, {"origin": lab.origin, **who, "pin": lab.pin, "out": str(out)})
            while True:
                line = browser.stdout.readline()
                if not line:
                    raise AssertionError("浏览器提前退出")
                message = json.loads(line)
                action = message["action"]
                if action == "log":
                    print(message["summary"], flush=True)
                elif action == "offer":
                    peer = next_signal("join")["peer"]
                    signal.send(json.dumps({"type": "offer", "peer": peer, "sdp": message["sdp"]}))
                    send(browser, next_signal("answer"))
                elif action == "rejoin":
                    assert next_signal("join")["peer"] != peer
                    print("原授权音频超时后重新验证，取得新席位")
                    send(browser, {})
                elif action == "event":
                    at = datetime.now(UTC).isoformat()
                    sound_event = {"id": str(uuid4()), "kind": "impact", "at": at, "confidence": .8}
                    assert phone.post(base+"/events", json={**proof, "events": [sound_event]}).status_code == 200
                    send(browser, {})
                elif action == "review":
                    key = proof["device_key"]
                    inbox = phone.post(base+"/reviews/inbox", json={"device_key": key}).json()["items"]
                    assert len(inbox) == 1
                    allow(phone, base, key, inbox[0])
                    send(browser, {})
                elif action == "revoke":
                    assert phone.post("/api/v1/auth/logout-all", json={"confirm": True}).status_code == 204
                    # 页面回查期间信令积压了租期和离席帧。限制撤销耗时，并逐帧检查类型。
                    began = monotonic()
                    try:
                        while True:
                            msg = json.loads(signal.recv(timeout=max(0, 3-(monotonic()-began))))
                            assert msg["type"] in ("lease", "left")
                    except ConnectionClosed as end:
                        assert end.rcvd.code == 4401 and monotonic()-began < 3
                        print("退出全部后信令关闭 4401，耗时 %.3f 秒" % (monotonic()-began))
                    send(browser, {})
                elif action == "done":
                    break
                else:
                    raise AssertionError(message.get("summary", "浏览器步骤未知"))
            assert browser.wait(timeout=10) == 0
        finally:
            timer.cancel()
            if browser.poll() is None:
                browser.terminate()
