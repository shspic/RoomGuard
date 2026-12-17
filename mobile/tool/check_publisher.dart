// 仅供回环联调。使用应用发送器，合成输入代替原生麦克风和缓冲队列。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:roomguard_monitor/live/client.dart';
import 'package:roomguard_monitor/live/publisher.dart';

class LoopClient extends RoomClient {
  LoopClient(super.address, super.installation, {super.trust});
  WebSocket? upstream;
  bool outage = false;
  @override
  Future<(WebSocket, String)> publish(Json device) async {
    if (outage) {
      await Future<void>.delayed(const Duration(milliseconds: 1250));
      outage = false;
    }
    final grant = await super.publish(device);
    upstream = grant.$1;
    return grant;
  }
}

Future<void> main() async {
  final clients = <LoopClient>[];
  final senders = <Publisher>[];
  final counters = [0, 0];
  bool quiet = false;
  bool skip = false;
  bool hold = false;
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      final cfg = jsonDecode(line) as Json;
      final action = cfg['action'];
      if (action == 'init') {
        if (!cfg['origin'].startsWith('https://127.0.0.1:')) {
          throw StateError('只接受回环来源');
        }
        for (int i = 0; i < 2; i++) {
          final trust = SecurityContext(withTrustedRoots: false)
            ..setTrustedCertificatesBytes(utf8.encode(cfg['pem']));
          final api = LoopClient(cfg['origin'], cfg['ids'][i], trust: trust);
          clients.add(api);
          await api.authenticate(
            'email',
            cfg['address'],
            'password',
            password: cfg['password'],
          );
          final device = await api.confirm(
            await api.offer(i == 0 ? '房间甲' : '房间乙', 'monitor'),
          );
          final bound = {...device, ...await api.verify(device)};
          await api.report(bound, 1, {
            'capture': 'capturing',
            'writing': 'writing',
            'transmission': 'local_only',
            'sound_alert': 'off',
            'last_reliable_write_at': DateTime.now().toUtc().toIso8601String(),
          });
          final ready = Completer<void>();
          int offset = 0;
          final clock = Stopwatch()..start();
          late Publisher sender;
          sender = Publisher(
            api,
            bound,
            () async {
              if (hold || clock.elapsedMilliseconds < 88) return null;
              clock.reset();
              if (skip) {
                skip = false;
                offset += 1600;
                counters[i]++;
              }
              final frame = ByteData(3224);
              frame.setUint32(0, 0x52473031);
              frame.setUint32(4, ++counters[i]);
              frame.setUint64(8, DateTime.now().millisecondsSinceEpoch - 100);
              frame.setUint64(16, offset);
              for (int n = 0; n < 1600; n++) {
                final value = quiet
                    ? 0
                    : (sin(
                                2 *
                                    pi *
                                    (i == 0 ? 523 : 787) *
                                    (offset + n) /
                                    16000,
                              ) *
                              15000)
                          .round();
                frame.setInt16(24 + 2 * n, value, Endian.little);
              }
              offset += 1600;
              return frame.buffer.asUint8List();
            },
            () async {},
            () {
              if (!ready.isCompleted && sender.state.startsWith('在线待听')) {
                ready.complete();
              }
            },
          );
          senders.add(sender);
          unawaited(sender.run());
          await ready.future.timeout(const Duration(seconds: 8));
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (counters.any((v) => v != 0)) throw StateError('空闲期间不应传输');
      } else if (action == 'end') {
        break;
      } else if (action == 'quiet') {
        quiet = true;
      } else if (action == 'normal') {
        quiet = false;
        hold = false;
      } else if (action == 'gap') {
        skip = true;
      } else if (action == 'hold') {
        hold = true;
      } else if (action == 'outage') {
        clients.first.outage = true;
        await clients.first.upstream!.close(4013);
      } else if (action == 'stats') {
        stdout.writeln(jsonEncode({
          'frames': counters,
          'status': senders.map((s) => s.state).toList(),
        }));
        continue;
      } else {
        throw StateError('未知动作');
      }
      stdout.writeln('ok');
    }
  } catch (e) {
    stdout.writeln(
      'failed ${e.runtimeType} ${senders.map((s) => s.state).join(" ")}',
    );
    exitCode = 1;
  } finally {
    for (final sender in senders) {
      sender.stop();
    }
    for (final client in clients) {
      client.close();
    }
  }
}
