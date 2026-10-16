import 'package:flutter/services.dart';

abstract interface class AudioBridge {
  Future<Map<String, Object?>> status();
  Future<void> requestPermission();
  Future<Map<String, Object?>> command(String method, [String? id]);
}

final class NativeAudioBridge implements AudioBridge {
  static const channel = MethodChannel('roomguard/audio');

  @override
  Future<Map<String, Object?>> status() => command('status');

  @override
  Future<void> requestPermission() async {
    await channel
        .invokeMethod<String>('requestPermission')
        .timeout(const Duration(seconds: 60));
  }

  @override
  Future<Map<String, Object?>> command(String method, [String? id]) async {
    final result = await channel
        .invokeMapMethod<String, Object?>(
          method,
          id == null ? null : {'id': id},
        )
        .timeout(const Duration(seconds: 10));
    if (result == null) throw StateError('原生音频模块没有返回状态');
    return result;
  }
}

final class AudioSnapshot {
  AudioSnapshot(this.data);
  final Map<String, Object?> data;

  String get state => data['state'] as String? ?? 'unknown';
  String get permission => data['permission'] as String? ?? 'undetermined';
  String? get error => data['lastError'] as String?;
  String? get playbackId => data['playbackId'] as String?;
  double get seconds => number(data['seconds']);
  bool get active =>
      data['engineRunning'] == true ||
      state == 'starting' ||
      state == 'recording';
  bool get hasRecentFrames =>
      state == 'recording' &&
      data['engineRunning'] == true &&
      finite(data['lastFrame']) &&
      finite(data['frameAgeSeconds']) &&
      seconds > 0 &&
      number(data['frameAgeSeconds']) >= 0 &&
      number(data['frameAgeSeconds']) <= 5;
  List<Map<String, Object?>> get segments => maps(data['segments']);
  List<Map<String, Object?>> get events => maps(data['events']);

  static List<Map<String, Object?>> maps(Object? value) => value is List
      ? value
            .whereType<Map>()
            .map((row) => Map<String, Object?>.from(row))
            .toList()
      : const [];

  static double number(Object? value) =>
      value is num && value.toDouble().isFinite ? value.toDouble() : 0;

  static bool finite(Object? value) => value is num && value.isFinite;
}
