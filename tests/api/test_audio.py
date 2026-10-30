from contextlib import contextmanager, ExitStack
import math
import struct

from fastapi import HTTPException
import pytest
from starlette.websockets import WebSocketDisconnect

from roomguard.audio import AudioHub
from conftest import pair, report, confirmation


def packet(sequence=0, frequency=440):
    # 明确合成的正弦波，仅用于协议和隔离检查，不冒充设备录音。
    samples = [int(5000 * math.sin(2 * math.pi * frequency * i / 16000)) for i in range(320)]
    return struct.pack('!4sIQ', b'RG01', sequence, 1700000000000 + sequence * 20) + struct.pack('<320h', *samples)


@contextmanager
def source(rig, device):
    body = report(rig)
    with rig.client.websocket_connect('/v1/audio/source', headers={
        'Authorization': 'Bearer ' + device['device_token'],
    }) as socket:
        socket.send_json({'type': 'source', 'format': 'pcm_s16le_16000_mono', 'report': body})
        assert socket.receive_json()['type'] == 'ready'
        socket.send_bytes(packet())
        assert socket.receive_json()['type'] == 'audio_started'
        yield socket, body


def listener(rig, device, headers=None):
    return rig.client.websocket_connect('/v1/audio/listen/' + device['device_id'], headers=headers or rig.owner)


def test_two_sources_and_multiple_listeners_are_isolated(rig):
    first, second = pair(rig), pair(rig)
    with source(rig, first) as (a, body_a), source(rig, second) as (b, body_b):
        with listener(rig, first) as one, listener(rig, first) as two, listener(rig, second) as other:
            for socket in (one, two, other):
                socket.send_json({'type': 'listen'})
                assert socket.receive_json()['type'] == 'ready'
            a.send_bytes(packet(1, 220))
            assert one.receive_bytes() == packet(1, 220)
            assert two.receive_bytes() == packet(1, 220)
            b.send_bytes(packet(1, 880))
            assert other.receive_bytes() == packet(1, 880)
            one.close()
            a.send_bytes(packet(2, 330))
            assert two.receive_bytes() == packet(2, 330)
            assert rig.app.state.audio_hub.sources[first['device_id']].capture_session_id == body_a['capture_session_id']


def test_other_account_cannot_listen_or_replace_source(rig):
    device = pair(rig)
    with source(rig, device):
        with pytest.raises(WebSocketDisconnect):
            with listener(rig, device, rig.other) as socket:
                socket.send_json({'type': 'listen'})
                socket.receive_json()
        with pytest.raises(WebSocketDisconnect):
            with rig.client.websocket_connect('/v1/audio/source', headers=rig.owner) as socket:
                socket.receive_json()


def test_browser_requires_origin_and_csrf(rig):
    device = pair(rig)
    response = rig.client.post('/v1/auth/login', headers={'Origin': 'http://testserver'}, json={
        'username': 'owner', 'password': rig.password, 'client': 'browser',
    })
    csrf = response.json()['csrf_token']
    with source(rig, device) as (publisher, _):
        with rig.client.websocket_connect('/v1/audio/listen/' + device['device_id'], headers={'Origin': 'http://testserver'}) as bad:
            bad.send_json({'type': 'listen', 'csrf_token': 'wrong'})
            assert bad.receive_json()['type'] == 'ended'
        with rig.client.websocket_connect('/v1/audio/listen/' + device['device_id'], headers={'Origin': 'http://testserver'}) as good:
            good.send_json({'type': 'listen', 'csrf_token': csrf})
            assert good.receive_json()['type'] == 'ready'
            publisher.send_bytes(packet(1))
            assert good.receive_bytes() == packet(1)


def test_logout_revokes_only_that_listener(rig):
    device = pair(rig)
    second = rig.client.post('/v1/auth/login', json={
        'username': 'owner', 'password': rig.password, 'client': 'mobile',
    }).json()
    headers = {'Authorization': 'Bearer ' + second['access_token']}
    with source(rig, device) as (publisher, _):
        with listener(rig, device) as old, listener(rig, device, headers) as independent:
            for socket in (old, independent):
                socket.send_json({'type': 'listen'}); assert socket.receive_json()['type'] == 'ready'
            rig.client.post('/v1/auth/logout', headers=rig.owner)
            publisher.send_bytes(packet(1))
            assert old.receive_json()['type'] == 'ended'
            assert independent.receive_bytes() == packet(1)


def test_source_stop_ends_listener_without_activating_microphone(rig):
    device = pair(rig)
    with source(rig, device) as (publisher, initial):
        with listener(rig, device) as receiver:
            receiver.send_json({'type': 'listen'}); receiver.receive_json()
            stopped = {**initial, 'report_seq': 1, 'capture': 'STOPPED', 'storage': 'READY'}
            publisher.send_json({'type': 'stopped', 'report': stopped})
            assert receiver.receive_json() == {'type': 'ended', 'reason': 'SOURCE_STOPPED'}
    assert not rig.app.state.audio_hub.sources


def test_unbind_revokes_media_and_device_access(rig):
    device = pair(rig)
    with source(rig, device) as (publisher, _):
        with listener(rig, device) as receiver:
            receiver.send_json({'type': 'listen'}); receiver.receive_json()
            grant = confirmation(rig, device, 'UNBIND_DEVICE')
            assert rig.client.post('/v1/devices/' + device['device_id'] + '/unbind', headers=rig.owner,
                json={'confirmation': grant, 'confirmed': True}).status_code == 204
            publisher.send_bytes(packet(1))
            assert receiver.receive_json()['type'] == 'ended'


def test_queues_capacity_replay_and_slow_client_are_bounded():
    hub = AudioHub()
    stream = hub.start('device', 'capture')
    hub.publish(stream, packet())
    listeners = [hub.listen('device')[1] for _ in range(4)]
    with pytest.raises(HTTPException) as full:
        hub.listen('device')
    assert full.value.status_code == 429
    with pytest.raises(HTTPException):
        hub.publish(stream, packet())
    for seq in range(1, 53): hub.publish(stream, packet(seq))
    assert all(item.queue.qsize() == 1 and item.closed for item in listeners)
    assert listeners[0].queue.get_nowait() == {'type': 'ended', 'reason': 'SLOW_LISTENER'}


def test_personal_https_rejects_cleartext_and_sets_secure_cookies(tmp_path):
    from fastapi.testclient import TestClient
    from roomguard.config import Settings
    from roomguard.main import create_app
    settings = Settings(database_url='sqlite:///' + (tmp_path / 'personal.db').as_posix(),
        personal_https=True, trusted_origins=('https://roomguard.example.ts.net',))
    app = create_app(settings)
    app.state.store.create_account('owner', 'synthetic-personal-password')
    with TestClient(app) as client:
        assert client.get('/v1/auth/session').status_code == 400
        assert client.get('/health').status_code == 200
    with TestClient(app, base_url='https://roomguard.example.ts.net') as client:
        response = client.post('/v1/auth/login', headers={'Origin': 'https://roomguard.example.ts.net'},
            json={'username': 'owner', 'password': 'synthetic-personal-password', 'client': 'browser'})
        assert response.status_code == 200
        assert all('Secure' in item for item in response.headers.get_list('set-cookie'))
