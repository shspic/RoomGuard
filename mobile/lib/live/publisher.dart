import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'client.dart';

/// 只读取用户已经开启的当前会话。没有收听端时不拉取录音。
class Publisher {
  Publisher(this.api, this.device, this.read, this.detach, this.changed);
  final RoomClient api;
  final Json device;
  final Future<Uint8List?> Function() read;
  final Future<void> Function() detach;
  final void Function() changed;
  bool enabled = true;
  bool connected = false;
  String state = '正在连接私网';
  String transmission = 'local_only';
  WebSocket? _socket;
  Timer? _retry;
  int _attempt = 0;
  int _count = 0;
  late final String _publication = _newPublication();

  static String _newPublication() {
    final random = Random.secure();
    return base64Url
        .encode(List.generate(16, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  void _show(String value, String actual) {
    if (state == value && actual == transmission) return;
    state = value;
    transmission = actual;
    changed();
  }

  void stop([String reason = '仅本机保存']) {
    enabled = false;
    connected = false;
    _retry?.cancel();
    unawaited(_socket?.close(1000));
    _socket = null;
    unawaited(detach());
    _show(reason, 'local_only');
  }

  Future<void> run() async {
    if (!enabled) return;
    _show('正在连接私网', _attempt > 0 ? 'interrupted' : 'local_only');
    WebSocket? socket;
    Timer? poll;
    try {
      final (channel, id) = await api.publish({
        ...device,
        'publication': _publication,
      });
      socket = channel;
      if (!enabled) return;
      _socket = channel;
      bool ready = false, reading = false;
      _count = 0;
      final pending = <int>{};
      final age = Stopwatch()..start();
      poll = Timer.periodic(const Duration(milliseconds: 32), (_) async {
        if (!enabled || _socket != channel || reading) return;
        if ((!ready || pending.isNotEmpty) && age.elapsedMilliseconds > 5000) {
          await channel.close(4013);
          return;
        }
        if (!ready || _count == 0 || pending.length >= 6) return;
        reading = true;
        try {
          final frame = await read();
          if (frame == null || !enabled || _socket != channel || _count == 0) {
            return;
          }
          if (pending.isEmpty) age.reset();
          pending.add(ByteData.sublistView(frame).getUint32(4));
          try {
            channel.add(frame);
          } catch (_) {
            // 读取期间连接可能已断，交由当前传输的退避流程处理。
            await channel.close(4013).catchError((_) {});
          }
        } catch (_) {
          if (enabled && _socket == channel) {
            stop('本机采集已结束或不可读，传输已停止。');
          }
        } finally {
          reading = false;
        }
      });
      await for (final event in channel) {
        if (!enabled || _socket != channel) return;
        final msg = jsonDecode(event as String) as Json;
        if (msg['type'] == 'ready' &&
            msg['stream'] == id &&
            msg['rate'] == 16000 &&
            msg['format'] == 's16le') {
          ready = true;
          connected = true;
          _attempt = 0;
          _show('在线待听 · 暂无收听端', 'local_only');
        } else if (ready && msg['type'] == 'demand') {
          _count = msg['count'] as int;
          if (_count == 0) {
            await detach();
            if (enabled) _show('在线待听 · 暂无收听端', 'local_only');
          } else {
            _show('$_count 端已接入 · 等待音频回执', 'unknown');
          }
        } else if (ready &&
            msg['type'] == 'ack' &&
            pending.remove(msg['seq'])) {
          age.reset();
          if (_count > 0) _show('向私网传输中 · $_count 端收听', 'sending');
        } else {
          stop('传输回执异常，请重新确认。');
          return;
        }
      }
      if ([4400, 4401, 4403, 4404].contains(channel.closeCode) && enabled) {
        stop('传输授权或音频失效，请核对角色、账号及设备时间。');
      }
    } on ApiError catch (e) {
      if (enabled &&
          ![
            'network',
            'storage_unavailable',
            'too_many_requests',
          ].contains(e.code)) {
        stop(e.message);
      }
    } catch (_) {
      // 传输失败不影响本地存档。只有仍获授权的原会话可以重连。
    } finally {
      connected = false;
      poll?.cancel();
      _socket = null;
      unawaited(socket?.close());
      if (enabled) {
        await detach();
        if (enabled) {
          final seconds = 1 << _attempt.clamp(0, 5);
          _attempt++;
          _show('传输中断 · $seconds 秒后重试', 'interrupted');
          _retry = Timer(Duration(seconds: seconds), run);
        }
      }
    }
  }
}
