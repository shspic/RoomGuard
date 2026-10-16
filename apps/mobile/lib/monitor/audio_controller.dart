import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'audio_bridge.dart';

final class AudioController extends ChangeNotifier {
  AudioController(this.bridge);
  final AudioBridge bridge;
  AudioSnapshot? snapshot;
  String? error;
  bool busy = false;
  bool _fetching = false;
  bool _disposed = false;
  int _revision = 0;
  DateTime? observedAt;
  Timer? _timer;

  bool get recent {
    if (error != null || observedAt == null) return false;
    final age = DateTime.now().difference(observedAt!);
    return !age.isNegative && age <= const Duration(seconds: 5);
  }

  bool get recording => recent && snapshot?.hasRecentFrames == true;

  void beginPolling() {
    unawaited(refresh());
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed) return;
      notifyListeners();
      unawaited(refresh());
    });
  }

  Future<void> refresh() async {
    if (_disposed || _fetching || busy) return;
    _fetching = true;
    final revision = _revision;
    try {
      final value = await bridge.status();
      if (!_disposed && revision == _revision) _accept(value);
    } catch (failure) {
      if (!_disposed && revision == _revision) error = _message(failure);
    } finally {
      _fetching = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> perform(String method, [String? id]) async {
    if (_disposed || (busy && method != 'stop' && method != 'stopPlayback')) {
      return;
    }
    busy = true;
    final revision = ++_revision;
    notifyListeners();
    try {
      if (method == 'requestPermission') {
        await bridge.requestPermission();
        final value = await bridge.status();
        if (!_disposed && revision == _revision) _accept(value);
      } else {
        final value = await bridge.command(method, id);
        if (!_disposed && revision == _revision) _accept(value);
      }
    } catch (failure) {
      if (!_disposed && revision == _revision) error = _message(failure);
    } finally {
      if (!_disposed && revision == _revision) {
        busy = false;
        notifyListeners();
      }
    }
  }

  void _accept(Map<String, Object?> value) {
    snapshot = AudioSnapshot(value);
    observedAt = DateTime.now();
    error = null;
  }

  String _message(Object failure) {
    if (failure is MissingPluginException) {
      return '当前平台没有 iOS 原生音频模块，请使用 iPhone 构建。';
    }
    if (failure is PlatformException) {
      return failure.message ?? '原生音频操作失败：${failure.code}';
    }
    if (failure is TimeoutException) return '原生模块未及时回应，当前录音状态待确认。';
    return '无法读取原生音频状态，请重新打开应用检查。';
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
