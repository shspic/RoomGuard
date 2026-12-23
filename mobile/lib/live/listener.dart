import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'client.dart';
import 'sign_in.dart';

class AudioFrame {
  const AudioFrame(this.seq, this.at, this.offset, this.pcm);
  final int seq, at, offset;
  final Uint8List pcm;
  int get end => offset + pcm.length ~/ 2;
  bool get silent => pcm.every((x) => x == 0);
  factory AudioFrame.parse(Uint8List packet, AudioFrame? previous, int now) {
    if (packet.length < 26 || packet.length > 3224 || packet.length.isOdd) {
      throw const FormatException();
    }
    final header = ByteData.sublistView(packet);
    final at = header.getUint64(8),
        seq = header.getUint32(4),
        offset = header.getUint64(16);
    if (header.getUint32(0) != 0x52473031 ||
        seq <= (previous?.seq ?? 0) ||
        offset < (previous?.end ?? 0) ||
        offset > 9007199254740991 ||
        (at - now).abs() > 10000) {
      throw const FormatException('帧顺序、长度或时间异常');
    }
    return AudioFrame(seq, at, offset, Uint8List.sublistView(packet, 24));
  }
  bool gap(AudioFrame? previous, Duration? idle) =>
      previous != null &&
      (seq != previous.seq + 1 ||
          offset != previous.end ||
          (idle?.inMilliseconds ?? 0) > 650);
}

/// 一次只用一个收听连接。播放证据取自本机播放器，收到包或握手成功都不等于正在播。
class MobileListener {
  MobileListener(this.api, this.device, this.scope, this.changed);
  final RoomClient api;
  final Json device, scope;
  final void Function() changed;
  String message = '准备收听', warning = '';
  bool enabled = true, ready = false, saving = false, silent = false;
  WebSocket? _socket;
  String? _stream;
  bool _permitted = false;
  int? _until;
  bool get canSave =>
      _permitted &&
      (_until == null || DateTime.now().millisecondsSinceEpoch < _until!);
  String? _lastState;
  DateTime? received, processed, _reported;
  int _head = 0, _attempt = 0;
  Timer? _retry;
  bool _started = false;
  Completer<void>? _ending;
  Json get _args => {...scope, 'session': _stream};

  void _show(String value) {
    if (message == value) return;
    message = value;
    changed();
  }

  void _report(String state) {
    final now = DateTime.now().toUtc();
    if (_stream == null ||
        (_lastState == state &&
            _reported != null &&
            now.difference(_reported!).inSeconds < 15)) {
      return;
    }
    _lastState = state;
    _reported = now;
    unawaited(
      api
          .update('devices/${device["device_id"]}/playback', {
            'stream': _stream,
            'state': state,
            'at': now.toIso8601String(),
            'received_at': received?.toIso8601String(),
            'processed_at': processed?.toIso8601String(),
            'silence': silent,
          })
          .catchError((_) {
            if (enabled) {
              warning = '本端播放报告未同步，请检查网络。';
              changed();
            }
          }),
    );
  }

  void observe(Json status) {
    if (!ready || !enabled) return;
    if (status['copyFailed'] == true) {
      saving = false;
      warning = '副本存档中断，请核对本机空间和已存时段。';
    }
    final now = DateTime.now().toUtc();
    final head = status['head'] as int?;
    if (head != null && head > _head && received != null) {
      _head = head;
      processed = now;
    }
    if (received == null) return;
    if (now.difference(received!).inMilliseconds > 1600) {
      _show('未收到新音频');
      _report('interrupted');
    } else if (processed == null ||
        now.difference(processed!).inMilliseconds > 1800) {
      _show('已收帧，等待播放器处理');
      _report('waiting');
    } else {
      _show(silent ? '实时收听中 · 有效静音' : '实时收听中');
      _report('playing');
    }
  }

  Future<void> toggleSave(bool next) async {
    if (!ready || !enabled || next == saving || (next && !canSave)) return;
    saving = next;
    changed();
    if (!next) await bridge.invokeMethod<void>('saveEnd', _args);
  }

  Future<void> stop() async {
    enabled = false;
    _retry?.cancel();
    final socket = _socket;
    if (socket != null) unawaited(socket.close());
    await _end(false);
  }

  Future<void> _end(bool interrupted) async {
    if (_ending != null) return _ending!.future;
    if (!_started) return;
    final pending = _ending = Completer<void>();
    _started = false;
    ready = false;
    saving = false;
    _report(interrupted ? 'interrupted' : 'ended');
    try {
      await bridge.invokeMethod<void>('listenEnd', {
        ..._args,
        'gap': interrupted,
      });
    } catch (_) {
      warning = '副本封存结果待核对，请查看本机录音。';
    } finally {
      pending.complete();
      _ending = null;
    }
  }

  Future<void> run() async {
    if (!enabled) return;
    _show('正在连接 ${device["name"]}');
    WebSocket? socket;
    Timer? timer;
    AudioFrame? previous;
    bool timeout = false;
    try {
      final (channel, id) = await api.listen({
        ...device,
        'expected_stream': _stream,
      });
      socket = channel;
      if (!enabled) return;
      if (_stream != null && _stream != id) {
        enabled = false;
        _show('音源会话已更换，请重新选择。');
        return;
      }
      _stream = id;
      _socket = channel;
      _head = 0;
      _lastState = null;
      received = processed = null;
      final clock = Stopwatch()..start();
      timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (clock.elapsedMilliseconds > (ready ? 3000 : 6500)) {
          timeout = true;
          unawaited(channel.close());
        }
      });
      await for (final event in channel) {
        if (!enabled || timeout || _socket != channel) break;
        if (!ready) {
          final message = jsonDecode(event as String) as Json;
          if (message['type'] != 'ready' ||
              message['stream'] != id ||
              message['rate'] != 16000 ||
              message['format'] != 's16le') {
            throw const FormatException();
          }
          _permitted = message['save'] == true;
          _until = message['until'] as int?;
          _started = true;
          await bridge.invokeMethod<void>('listenStart', {
            ..._args,
            'source': device['device_id'],
          });
          if (!enabled) break;
          ready = true;
          clock.reset();
          _show('已接入，等待音频');
          _report('waiting');
          continue;
        }
        final now = DateTime.now().toUtc();
        final frame = AudioFrame.parse(
          event as Uint8List,
          previous,
          now.millisecondsSinceEpoch,
        );
        final gap = frame.gap(previous, clock.elapsed);
        clock.reset();
        if (gap) {
          warning = '曾有断流，副本按实际收到的时段分段。';
          processed = null;
        }
        received = now;
        silent = frame.silent;
        previous = frame;
        _attempt = 0;
        await bridge.invokeMethod<void>('listenData', {
          ..._args,
          'pcm': frame.pcm,
          'at': frame.at,
          'save': saving && canSave,
          'gap': gap,
        });
      }
      if (enabled &&
          !timeout &&
          [4400, 4401, 4403, 4404, 4409, 4429].contains(channel.closeCode)) {
        enabled = false;
        _show(channel.closeCode == 4429 ? '该音源的四个席位已满。' : '原收听授权或音源已结束，请核对。');
      }
    } on ApiError catch (e) {
      if (enabled &&
          ![
            'network',
            'storage_unavailable',
            if (_stream != null) 'no_stream',
          ].contains(e.code)) {
        enabled = false;
        _show(e.message);
      }
    } on PlatformException catch (e) {
      enabled = false;
      _show(e.message ?? '播放器异常，请重新连接。');
    } on FormatException {
      enabled = false;
      _show('音频格式、时刻或顺序异常，已断开。');
    } catch (_) {
      // 当前连接异常。仍选中原设备时按下方退避重连。
    } finally {
      timer?.cancel();
      _socket = null;
      unawaited(socket?.close());
      await _end(true);
      if (enabled) {
        final seconds = 1 << _attempt.clamp(0, 5);
        _attempt++;
        _show('收听中断 · $seconds 秒后重连，保存需重新开启');
        _retry = Timer(Duration(seconds: seconds), run);
      }
      changed();
    }
  }
}
