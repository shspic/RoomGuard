import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:roomguard/android_main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('roomguard/android');
  final calls = <String>[];
  Map<String, dynamic> status = {};
  Completer<bool>? pendingStart;
  setUp(() {
    calls.clear(); pendingStart = null;
    status = {'state': 'stopped', 'mode': 'STOPPED', 'seconds': 0.0,
      'microphone': false, 'notifications': false, 'paired': false, 'segments': []};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'status') return status;
        if (call.method == 'permissions') {
          status['microphone'] = true; status['notifications'] = true;
          return status;
        }
        if (call.method == 'start') return pendingStart?.future ?? true;
        if (call.method == 'stop') { status['mode'] = 'STOPPED'; return true; }
        return true;
      });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

  testWidgets('打开安卓界面不主动申请权限或录音，申请权限不启动', (tester) async {
    await tester.pumpWidget(const AndroidGuardApp()); await tester.pump();
    expect(calls.where((value) => value == 'start' || value == 'permissions'), isEmpty);
    await tester.tap(find.text('申请麦克风与运行通知权限')); await tester.pump();
    expect(calls.where((value) => value == 'permissions').length, 1);
    expect(calls.contains('start'), false);
    expect(find.text('停止录音 / 结束收听'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('开始调用仍在等待时停止入口可用，迟到响应不伪造录音状态', (tester) async {
    pendingStart = Completer<bool>();
    await tester.pumpWidget(const AndroidGuardApp()); await tester.pump();
    await tester.ensureVisible(find.text('本人主动开始录音'));
    await tester.tap(find.text('本人主动开始录音')); await tester.pump();
    expect(calls.contains('start'), true);
    await tester.ensureVisible(find.text('停止录音 / 结束收听'));
    await tester.tap(find.text('停止录音 / 结束收听')); await tester.pump();
    expect(calls.contains('stop'), true);
    pendingStart!.complete(true); await tester.pump(const Duration(milliseconds: 600)); await tester.pump();
    expect(find.text('正在录音'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
