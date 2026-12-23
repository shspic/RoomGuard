import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'live/client.dart';
import 'live/opus.dart';

/// 直连的数据通道只传已授权的音频包，没有采集或文件读取能力。
Future<(WebSocket, String)> openRtc(
  RoomClient client,
  Json device,
  bool publish,
) async {
  final grant = await client.mediaGrant(device, publish);
  if (!publish && grant['transport'] != 'rtc') {
    throw ApiError('transport', '手机采用私网转发，请选择相同传输方式。');
  }
  final codec = grant['codec'] == 'opus' ? await OpusLane.open(publish) : null;
  late (WebSocket, String) opened;
  try {
    opened = await client.mediaOpen(grant, path: '/ws/v1/rtc');
  } catch (_) {
    codec?.close();
    rethrow;
  }
  final (wire, id) = opened;
  final events = StreamController<dynamic>();
  final lane = _Lane(
    wire,
    publish,
    events,
    grant['ice'] as Json? ?? {},
    codec,
    () async {
      final fresh = await client.mediaRequest(
        'devices/${device["device_id"]}/ice',
        {
          'device_key': device['device_key'],
          'role_version': device['role_version'],
        },
      );
      return fresh['ice'] as Json;
    },
  );
  lane.begin();
  return (lane, id);
}

class _Lane extends StreamView<dynamic> implements WebSocket {
  _Lane(this.wire, this.publish, this.events, this.ice, this.codec, this.renew)
    : super(events.stream);
  Json ice;
  final Future<Json> Function() renew;
  final iceAge = Stopwatch()..start();
  Future<Json>? renewing;
  final OpusLane? codec;
  final WebSocket wire;
  final bool publish;
  final StreamController<dynamic> events;
  final peers = <String, RTCPeerConnection>{};
  final channels = <String, RTCDataChannel>{};
  final pending = <int>{};
  final lease = Stopwatch()..start();
  Timer? watchdog;
  bool ended = false;
  int? endedCode;

  void begin() {
    watchdog = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (lease.elapsedMilliseconds > 3500) unawaited(close(1013));
    });
    wire.listen(
      (raw) {
        if (ended) return;
        try {
          final v = jsonDecode(raw as String) as Json;
          if (v['type'] == 'lease') {
            lease.reset();
          } else if (v['type'] == 'ready') {
            events.add(raw);
          } else {
            unawaited(
              signal(v).catchError((Object _) async {
                await close(4400);
              }),
            );
          }
        } catch (_) {
          unawaited(close(4400));
        }
      },
      onDone: () => unawaited(close(wire.closeCode)),
      onError: (_) => unawaited(close(1013)),
    );
  }

  void demand() {
    if (!publish || ended) return;
    final n = channels.values
        .where((v) => v.state == RTCDataChannelState.RTCDataChannelOpen)
        .length;
    events.add(jsonEncode({'type': 'demand', 'count': n}));
    if (n == 0 && pending.isNotEmpty) {
      // 没有对端回执时结束此传输，禁止伪造接收确认。
      unawaited(close(1013));
    }
  }

  void attach(String id, RTCDataChannel channel) {
    if (ended || !peers.containsKey(id) || channel.label != 'roomguard') {
      unawaited(channel.close());
      return;
    }
    channels[id] = channel;
    channel.onDataChannelState = (state) {
      if (ended || channels[id] != channel) return;
      if (state == RTCDataChannelState.RTCDataChannelClosed) {
        channels.remove(id);
        if (!publish) unawaited(close(1013));
      }
      demand();
    };
    channel.onMessage = (message) {
      if (ended ||
          channels[id] != channel ||
          lease.elapsedMilliseconds > 3500) {
        return;
      }
      if (publish) {
        if (!message.isBinary) {
          final seq = int.tryParse(message.text);
          if (seq != null && pending.remove(seq)) {
            events.add(jsonEncode({'type': 'ack', 'seq': seq}));
          }
        }
      } else if (message.isBinary) {
        late Uint8List data;
        try {
          data = codec?.unpack(message.binary) ?? message.binary;
        } catch (_) {
          unawaited(close(4400));
          return;
        }
        if (data.length < 26 ||
            data.length > 3224 ||
            data.length.isOdd ||
            ByteData.sublistView(data).getUint32(0) != 0x52473031) {
          unawaited(close(4400));
          return;
        }
        events.add(data);
        final seq = ByteData.sublistView(data).getUint32(4);
        unawaited(
          channel
              .send(RTCDataChannelMessage(seq.toString()))
              .catchError((_) => close(1013)),
        );
      }
    };
    demand();
  }

  Future<void> signal(Json msg) async {
    final id = msg['peer'] as String;
    if (msg['type'] == 'left') {
      final channel = channels.remove(id);
      final peer = peers.remove(id);
      demand();
      await channel?.close();
      await peer?.dispose();
      return;
    }
    if (msg['type'] == 'answer' && publish) {
      await peers[id]?.setRemoteDescription(
        RTCSessionDescription(msg['sdp'], 'answer'),
      );
      return;
    }
    if (msg['type'] != (publish ? 'join' : 'offer') || peers.containsKey(id)) {
      return;
    }
    if (publish && codec != null && iceAge.elapsed.inMinutes >= 50) {
      try {
        ice = await (renewing ??= renew());
        iceAge.reset();
      } finally {
        renewing = null;
      }
      if (ended) return;
    }
    final pc = await createPeerConnection(ice);
    if (ended) {
      await pc.dispose();
      return;
    }
    peers[id] = pc;
    final ready = Completer<void>();
    pc.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !ready.isCompleted) {
        ready.complete();
      }
    };
    if (publish) {
      attach(
        id,
        await pc.createDataChannel(
          'roomguard',
          RTCDataChannelInit()..ordered = true,
        ),
      );
    } else {
      pc.onDataChannel = (c) => attach(id, c);
      await pc.setRemoteDescription(RTCSessionDescription(msg['sdp'], 'offer'));
    }
    final local = publish ? await pc.createOffer() : await pc.createAnswer();
    await pc.setLocalDescription(local);
    await ready.future.timeout(
      const Duration(milliseconds: 5500),
      onTimeout: () {},
    );
    if (ended || peers[id] != pc) return;
    final description = await pc.getLocalDescription();
    if (!ended && peers[id] == pc) {
      wire.add(
        jsonEncode({'type': local.type, 'peer': id, 'sdp': description?.sdp}),
      );
    }
  }

  @override
  void add(dynamic packet) {
    if (ended ||
        !publish ||
        packet is! Uint8List ||
        lease.elapsedMilliseconds > 3500) {
      return;
    }
    final n = ByteData.sublistView(packet).getUint32(4);
    final encoded = codec?.pack(packet) ?? packet;
    pending.add(n);
    for (final c in channels.values.toList()) {
      if (c.state == RTCDataChannelState.RTCDataChannelOpen &&
          (c.bufferedAmount ?? 0) < 32000) {
        unawaited(
          c.send(RTCDataChannelMessage.fromBinary(encoded)).catchError((
            _,
          ) async {
            await c.close();
          }),
        );
      }
    }
  }

  @override
  int? get closeCode => endedCode;
  @override
  Future<void> close([int? code, String? reason]) async {
    if (ended) return;
    ended = true;
    endedCode = code;
    watchdog?.cancel();
    codec?.close();
    unawaited(events.close());
    unawaited(wire.close(code == 1000 ? 1000 : 4013).catchError((_) {}));
    for (final pc in peers.values.toList()) {
      try {
        await pc.dispose();
      } catch (_) {
        /* 原生连接可能已随页面释放。 */
      }
    }
    peers.clear();
    channels.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
