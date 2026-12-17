import 'dart:async';
import 'dart:convert';
import 'dart:io' show WebSocket;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:roomguard_monitor/live/client.dart';
import 'package:roomguard_monitor/live/sign_in.dart';
import 'package:roomguard_monitor/live_main.dart';

// 正式首页与轮询计时器，登录后的服务响应、系统验证、采录和传输均为合成夹具。
class Phone implements RoomClient {
  @override
  String get origin => 'https://example.invalid';
  @override
  String? account = 'owner';
  @override
  String get platform => 'android';
  @override
  Future<(WebSocket, String)> Function(RoomClient, Json, bool)? rtc;
  @override
  void close() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  bool paired = true, recording = true, verified = false, finished = false;
  final calls = <String>[], receipts = <String>[], uploads = <String>[];
  final waiting = Completer<Json>();
  Completer<bool>? authentication;
  final end = DateTime.now().millisecondsSinceEpoch - 1000;
  int reports = 0;
  String? command;

  @override
  Future<Json> me() async => {'address': '合成账号'};
  @override
  Future<List<Json>> devices() async => [];
  @override
  Future<List> events() async => [];
  @override
  Future<Json> verify(Json device) async {
    if (!paired) throw ApiError('device_not_found', '配对已失效');
    return {
      ...device,
      'name': '合成监测端',
      'role': 'monitor',
      'role_version': 1,
      'last_sequence': reports,
    };
  }

  @override
  Future<Json> report(Json device, int sequence, Json snapshot) async {
    expect(sequence, ++reports);
    final next = command;
    command = null;
    return {
      'commands': [
        if (next != null)
          <String, dynamic>{
            'id': next,
            'kind': next,
            'session': 's1',
            'state': 'sent',
            'expires_at': DateTime.now()
                .add(const Duration(minutes: 1))
                .toIso8601String(),
          },
      ],
    };
  }

  @override
  Future<Json> mediaRequest(String path, [Json? body]) async {
    if (path.endsWith('/inbox')) {
      return {
        'items': [
          <String, dynamic>{
            'id': 'request1',
            'start_ms': end - 2000,
            'end_ms': end,
            'expires_ms': end + 300000,
            'clips': [],
          },
        ],
      };
    }
    if (path.endsWith('/finish')) {
      finished = true;
      return {};
    }
    expect(path, endsWith('/receipt'));
    final id = path.split('/')[3];
    receipts.add('$id-${body!["state"]}');
    return {
      'state': body['state'],
      'id': id,
      'expires_at': DateTime.now()
          .add(const Duration(minutes: 1))
          .toIso8601String(),
    };
  }

  @override
  Future<Json> upload(String path, String deviceKey, Uint8List bytes) async {
    uploads.add(path.split('/').reversed.elementAt(1));
    return uploads.length == 1 ? waiting.future : <String, dynamic>{};
  }

  Future<dynamic> native(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'binding':
        return jsonEncode({'device_id': 'd1', 'device_key': 'fixture'});
      case 'status':
        final mine = paired && call.arguments?['device'] == 'd1';
        return {
          'active': recording,
          'mine': mine,
          'stopProtected': recording,
          if (mine) ...{
            'capture': recording ? 'capturing' : 'stopped',
            'writing': recording ? 'writing' : 'stopped',
            // 两种原生端在已停录的快照中仍保留上一次会话标识。
            'session': 's1',
            'kind': 'monitor',
            'locked': false,
            'protected': true,
          },
        };
      case 'authenticate':
        if (call.arguments['reason'] == '允许在线收听') {
          return authentication?.future ?? verified;
        }
        expect(call.arguments['reason'], '停止本机录音');
        return verified;
      case 'stop':
        expect(call.arguments['remote'] == true || verified, isTrue);
        recording = false;
        return null;
      case 'clips':
        return [
          for (int i = 0; i < 2; i++)
            {
              'id': 'p$i',
              'state': 'tail',
              'start': end - 2000 + i * 1000,
              'end': end - 1000 + i * 1000,
            },
        ];
      case 'readRange':
        return Uint8List(32044);
      case 'forget':
      case 'stopPlayback':
      case 'origin':
        return null;
      default:
        throw PlatformException(code: 'unexpected');
    }
  }
}

Future<void> tap(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder);
  await t.pump(const Duration(milliseconds: 200));
  await t.tap(finder);
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
  await t.pump();
}

Future<Phone> openMonitor(WidgetTester t) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(390, 844);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  final phone = Phone();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(bridge, phone.native);
  addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await t.pumpWidget(const RoomGuardLive());
  t.widget<SignIn>(find.byType(SignIn)).connected(phone, await phone.me());
  await t.pumpAndSettle();
  return phone;
}

Future<Phone> openRequest(WidgetTester t) async {
  final phone = await openMonitor(t);
  await tap(t, find.text('主控取件申请'));
  await tap(t, find.textContaining('申请 request1'));
  expect(find.text('批准本次'), findsOneWidget, reason: t.widgetList<Text>(find.byType(Text)).map((v) => v.data).join('|'));
  return phone;
}

void main() {
  for (final label in ['切换到主控', '解除配对', '允许在线收听', '退出全部会话']) {
    testWidgets('$label 确认停留 60 秒，可收命令，取消后保持原机监测', (t) async {
      final phone = await openMonitor(t);
      if (label == '退出全部会话') await tap(t, find.text('账号安全'));
      phone.verified = true;
      await tap(t, find.text(label));
      expect(find.text('取消'), findsOneWidget);
      final initial = phone.reports;
      phone.command = 'query';
      await t.pump(const Duration(seconds: 60));
      expect(phone.reports, initial + 4);
      expect(phone.receipts, contains('query-success'));
      await tap(t, find.text('取消'));
      expect(phone.recording, isTrue);
      expect(phone.calls, isNot(contains('stop')));
      expect(phone.calls, isNot(contains('forget')));
      expect(phone.calls, isNot(contains('mediaRead')));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('允许在线收听确认期间撤销配对，旧授权弹框失效且保留停止入口', (t) async {
    final phone = await openMonitor(t);
    phone.verified = true;
    await tap(t, find.text('允许在线收听'));
    expect(find.text('允许本次传输'), findsOneWidget);
    phone.paired = false;
    await t.pump(const Duration(seconds: 16));
    await t.pumpAndSettle();
    expect(find.text('允许本次传输'), findsNothing);
    expect(find.text('停止本机录音'), findsOneWidget);
    expect(phone.calls, contains('forget'));
    expect(phone.recording, isTrue);
    expect(phone.calls, isNot(contains('mediaRead')));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('本机验证等待期间停止监测，迟到的验证不授予传输', (t) async {
    final phone = await openMonitor(t);
    phone.authentication = Completer<bool>();
    await tap(t, find.text('允许在线收听'));
    final initial = phone.reports;
    phone.command = 'stop';
    await t.pump(const Duration(seconds: 60));
    expect(phone.reports, initial + 4);
    expect(phone.receipts, contains('stop-success'));
    expect(phone.recording, isFalse);
    phone.authentication!.complete(true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('允许本次传输'), findsNothing);
    await t.pumpAndSettle();
    expect(find.text('允许本次传输'), findsNothing);
    expect(phone.calls, isNot(contains('mediaRead')));
    expect(phone.calls, isNot(contains('start')));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('取件弹框与上传各等待 60 秒，心跳持续，命令执行且两段串行', (t) async {
    final phone = await openRequest(t);
    final initial = phone.reports;
    phone.command = 'query';
    await t.pump(const Duration(seconds: 60));
    expect(phone.reports, initial + 4);
    expect(phone.receipts, contains('query-success'));
    expect(phone.uploads, isEmpty);
    await tap(t, find.text('批准本次'));
    expect(phone.uploads, ['p0']);
    final before = phone.reports;
    phone.command = 'stop';
    await t.pump(const Duration(seconds: 60));
    expect(phone.reports, before + 4);
    expect(phone.receipts, contains('stop-success'));
    expect(phone.recording, isFalse);
    expect(phone.uploads, ['p0']);
    phone.waiting.complete({});
    await t.pump();
    expect(phone.uploads, ['p0', 'p1']);
    expect(phone.finished, isTrue);
    expect(phone.calls, isNot(contains('start')));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('上传中解绑禁止后续取件，持机人可见任务，验证后才能停止', (t) async {
    final phone = await openRequest(t);
    await tap(t, find.text('批准本次'));
    expect(phone.uploads, ['p0']);
    phone.paired = false;
    await t.pump(const Duration(seconds: 16));
    await t.pump();
    expect(phone.calls, contains('forget'));
    expect(phone.recording, isTrue);
    expect(find.textContaining('仍有本机录音任务'), findsOneWidget);
    expect(find.text('本机录音'), findsNothing);
    await tap(t, find.text('停止本机录音'));
    expect(phone.recording, isTrue);
    phone.verified = true;
    await tap(t, find.text('停止本机录音'));
    expect(phone.recording, isFalse);
    phone.waiting.complete({});
    await t.pump();
    expect(phone.uploads, ['p0']);
    expect(phone.finished, isFalse);
    expect(phone.calls, isNot(contains('start')));
    expect(phone.calls.where((v) => v == 'authenticate'), hasLength(2));
    await t.pumpWidget(const SizedBox.shrink());
  });
}
