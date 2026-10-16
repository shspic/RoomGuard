import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roomguard/monitor/audio_bridge.dart';
import 'package:roomguard/monitor/audio_controller.dart';
import 'package:roomguard/monitor/monitor_app.dart';

Map<String, Object?> state({
  String mode = 'idle',
  bool engine = false,
  double? age,
  double seconds = 0,
}) => {
  'state': mode,
  'permission': 'granted',
  'engineRunning': engine,
  'frameAgeSeconds': age,
  'lastFrame': age == null ? null : 1_700_000_000,
  'seconds': seconds,
  'segments': <Object?>[],
  'events': <Object?>[],
};

final class TestBridge implements AudioBridge {
  final commands = <String>[];
  Map<String, Object?> value = state();
  bool disconnected = false;
  Completer<Map<String, Object?>>? pending;
  Completer<Map<String, Object?>>? pendingStart;

  @override
  Future<Map<String, Object?>> status() async {
    commands.add('status');
    if (disconnected) throw MissingPluginException();
    return pending?.future ?? value;
  }

  @override
  Future<void> requestPermission() async {
    commands.add('requestPermission');
  }

  @override
  Future<Map<String, Object?>> command(String method, [String? id]) async {
    commands.add(method);
    if (method == 'start' && pendingStart != null) return pendingStart!.future;
    value = state(
      mode: method == 'start' ? 'starting' : 'stopped',
      engine: method == 'start',
    );
    return value;
  }
}

void main() {
  test('没有实际写入帧或证据陈旧时不能显示正在录音', () {
    expect(
      AudioSnapshot(state(mode: 'starting', engine: true)).hasRecentFrames,
      isFalse,
    );
    expect(
      AudioSnapshot(state(mode: 'recording', engine: true, age: 6))
          .hasRecentFrames,
      isFalse,
    );
    expect(
      AudioSnapshot(state(mode: 'recording', engine: false, age: 0))
          .hasRecentFrames,
      isFalse,
    );
    expect(
      AudioSnapshot(
        state(mode: 'recording', engine: true, age: 0.5, seconds: 1),
      ).hasRecentFrames,
      isTrue,
    );
    expect(
      AudioSnapshot(
        state(mode: 'recording', engine: true, age: double.nan, seconds: 1),
      ).hasRecentFrames,
      isFalse,
    );
  });

  test('写入时长来自原生快照，通信失败后不继续显示正在录音', () async {
    final bridge = TestBridge()
      ..value = state(mode: 'recording', engine: true, age: 0, seconds: 23.5);
    final controller = AudioController(bridge);
    addTearDown(controller.dispose);
    await controller.refresh();
    await controller.refresh();
    expect(controller.snapshot!.seconds, 23.5);
    bridge.disconnected = true;
    await controller.refresh();
    expect(controller.recording, isFalse);
    expect(controller.snapshot!.seconds, 23.5);
  });

  test('停止之后不接受较早状态查询的迟到结果', () async {
    final bridge = TestBridge()..pending = Completer<Map<String, Object?>>();
    final controller = AudioController(bridge);
    addTearDown(controller.dispose);
    final earlier = controller.refresh();
    await controller.perform('stop');
    bridge.pending!.complete(state(mode: 'recording', engine: true, age: 0));
    await earlier;
    expect(controller.snapshot!.state, 'stopped');
    expect(controller.recording, isFalse);
  });

  testWidgets('打开页面只读状态，开始需要点击，始终保留停止入口', (tester) async {
    final bridge = TestBridge();
    await tester.pumpWidget(RoomGuardMonitor(bridge: bridge));
    await tester.pump();
    expect(bridge.commands, ['status']);
    expect(find.text('尚未开始录音'), findsOneWidget);
    expect(find.text('停止录音'), findsOneWidget);
    await tester.tap(find.text('开始录音'));
    await tester.pump();
    expect(bridge.commands, ['status', 'start']);
    expect(find.text('正在启动 · 等待有效音频'), findsOneWidget);
    await tester.tap(find.text('停止录音'));
    await tester.pump();
    expect(bridge.commands.last, 'stop');
    expect(find.text('录音已停止'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('开始动作仍在等待时也可停止，不接受随后迟到的开始结果', () async {
    final bridge = TestBridge()
      ..pendingStart = Completer<Map<String, Object?>>();
    final controller = AudioController(bridge);
    addTearDown(controller.dispose);
    final starting = controller.perform('start');
    expect(controller.busy, isTrue);
    await controller.perform('stop');
    expect(bridge.commands, ['start', 'stop']);
    expect(controller.busy, isFalse);
    bridge.pendingStart!.complete(
      state(mode: 'recording', engine: true, age: 0, seconds: 2),
    );
    await starting;
    expect(controller.snapshot!.state, 'stopped');
    expect(controller.recording, isFalse);
  });

  testWidgets('拒绝权限时禁止开始，申请权限不会开始录音', (tester) async {
    final bridge = TestBridge()..value = {...state(), 'permission': 'denied'};
    await tester.pumpWidget(RoomGuardMonitor(bridge: bridge));
    await tester.pump();
    final start = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '开始录音'),
    );
    expect(start.onPressed, isNull);
    expect(bridge.commands, ['status']);
    await tester.tap(find.text('申请麦克风权限'));
    await tester.pump();
    expect(bridge.commands, ['status', 'requestPermission', 'status']);
    expect(bridge.commands.contains('start'), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
