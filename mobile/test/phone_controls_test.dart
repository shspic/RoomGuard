import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:roomguard_monitor/live/activity.dart';
import 'package:roomguard_monitor/live/client.dart';
import 'package:roomguard_monitor/live/health.dart';
import 'package:roomguard_monitor/live/listener.dart';
import 'package:roomguard_monitor/live/monitor_panel.dart';
import 'package:roomguard_monitor/live/retention.dart';
import 'package:roomguard_monitor/live/sign_in.dart';
import 'package:roomguard_monitor/theme.dart';

const device = <String, dynamic>{
  'name': '合成设备',
  'device_id': 'd1',
  'role': 'monitor',
  'role_version': 2,
  'device_key': 'fixture',
};

class Fixture implements RoomClient {
  @override
  String get platform => 'android';
  @override
  Future<Json> verify(Json d) async => d;
  late Future<Json> Function(String, Json?) respond;
  @override
  Future<Json> mediaRequest(String path, [Json? body]) => respond(path, body);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Json command(String id, DateTime expires) => {
  'id': id,
  'state': 'sent',
  'session': 'session',
  'kind': 'stop',
  'expires_at': expires.toUtc().toIso8601String(),
};

Widget app(Widget body) => MaterialApp(
  locale: const Locale('zh', 'CN'),
  supportedLocales: const [Locale('zh', 'CN')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: roomTheme(false),
  home: body,
);

void main() {
  test('设备报告隔离本机录音、无写入时间、静音与告警故障', () {
    final current = <String, dynamic>{
      'active': true,
      'mine': true,
      'kind': 'monitor',
      'session': 's',
      'capture': 'capturing',
      'silent': true,
      'writing': 'writing',
      'soundAlert': true,
      'alertFailed': true,
    };
    final report = monitorReport(current, 'sending', true);
    expect(report['silence'], true);
    expect(report['writing'], 'unknown');
    expect(report['sound_alert'], 'failed');
    expect(report['share_allowed'], true);
    for (final changed in [
      {'kind': 'local'},
      {'mine': false},
      {'stopping': true},
    ]) {
      final hidden = monitorReport({...current, ...changed}, 'sending', true);
      expect(hidden['session'], isNull);
      expect(hidden['capture'], 'unknown');
      expect(hidden['share_allowed'], false);
    }
  });

  test('回执断线只补传原结果，不重做命令', () async {
    final future = DateTime.now().add(const Duration(minutes: 1));
    final api = Fixture();
    final states = <String>[];
    api.respond = (path, body) async {
      expect(path, 'devices/d1/commands/test/receipt');
      expect(body!['role_version'], 2);
      states.add(body['state']);
      if (states.length == 3) throw ApiError('network', '合成断线');
      return {
        'id': 'test',
        'state': body['state'],
        'expires_at': future.toIso8601String(),
      };
    };
    final handler = DeviceCommands();
    final batch = [command('test', future)];
    int runs = 0;
    Future<String?> execute(
      String kind,
      String? session,
      DateTime expiry,
    ) async {
      expect(kind, 'stop');
      expect(session, 'session');
      runs++;
      return null;
    }

    await expectLater(
      handler.apply(api, device, batch, execute),
      throwsA(isA<ApiError>()),
    );
    await handler.apply(api, device, batch, execute);
    expect(runs, 1);
    expect(states, ['received', 'running', 'success', 'success']);
  });

  test('原时限或执行许可已过期、服务拒绝和错回执均不执行', () async {
    final past = DateTime.now().subtract(const Duration(seconds: 2));
    final future = DateTime.now().add(const Duration(minutes: 1));
    final handler = DeviceCommands();
    final api = Fixture();
    final states = <String>[];
    api.respond = (path, body) async {
      final id = path.split('/')[3];
      states.add('$id-${body!["state"]}');
      if (body['state'] == 'failed') expect(body['reason'], 'expired');
      return {
        'id': id == 'wrong' ? 'another' : id,
        'state': id == 'refused' ? 'failed' : body['state'],
        'expires_at': (body['state'] == 'running' ? past : future)
            .toIso8601String(),
      };
    };
    var runs = 0;
    await handler.apply(
      api,
      device,
      [
        command('past', past),
        command('wrong', future),
        command('refused', future),
        command('late', future),
      ],
      (kind, session, expiry) async {
        runs++;
        return null;
      },
    );
    expect(runs, 0);
    expect(states, [
      'wrong-received',
      'refused-received',
      'late-received',
      'late-running',
      'late-failed',
    ]);
  });

  test('站内提醒跳过误报，角色切换后丢弃迟到结果', () async {
    final api = Fixture();
    final reminders = StationReminders();
    final sample = <String, dynamic>{
      'events': [
        <String, dynamic>{'kind': 'loud', 'false_alarm': true},
        <String, dynamic>{'kind': 'lost', 'false_alarm': false},
      ],
    };
    api.respond = (path, body) async => sample;
    await reminders.refresh(api, [device]);
    expect(reminders.latest['d1']?['kind'], 'lost');
    final pending = Completer<Json>();
    api.respond = (path, body) => pending.future;
    final late = reminders.refresh(api, [device]);
    reminders.clear();
    pending.complete(sample);
    await late;
    expect(reminders.latest, isEmpty);
  });

  test('有效静音帧、序号和断流证据分开判断', () {
    Uint8List frame(int n, int offset) {
      final b = ByteData(26)
        ..setUint32(0, 0x52473031)
        ..setUint32(4, n)
        ..setUint64(8, 1200)
        ..setUint64(16, offset);
      return b.buffer.asUint8List();
    }

    final first = AudioFrame.parse(frame(1, 0), null, 1201);
    expect(first.silent, true);
    final second = AudioFrame.parse(frame(2, 1), first, 1202);
    expect(second.gap(first, Duration.zero), false);
    expect(second.gap(first, const Duration(seconds: 1)), true);
    expect(
      AudioFrame.parse(frame(4, 2), second, 1203).gap(second, Duration.zero),
      true,
    );
    expect(
      () => AudioFrame.parse(frame(1, 0), second, 1202),
      throwsFormatException,
    );
  });

  test('留存不限时无建议，按音源内天数和空间从旧到新筛选，保留写入段', () {
    final now = DateTime(2026, 12, 15);
    Json sample(int days, int mib, String state) => {
      'state': state,
      'bytes': mib * 1024 * 1024,
      'end': now.subtract(Duration(days: days)).millisecondsSinceEpoch,
    };
    final old = sample(10, 5, 'complete'), newer = sample(1, 154, 'tail');
    final rows = [sample(0, 102, 'writing'), newer, old, sample(0, 2, 'tail')];
    expect(const Retention(0, 0).candidates(rows, now), isEmpty);
    expect(const Retention(7, 0).candidates(rows, now), [old]);
    expect(const Retention(7, 256).candidates(rows, now), [old, newer]);
    expect(rows.length, 4);
  });

  test('跨段缺口只依据封存索引，重叠去重，损坏和在写不算覆盖', () {
    final start = DateTime(2026, 12, 15, 10);
    int at(int minutes) =>
        start.add(Duration(minutes: minutes)).millisecondsSinceEpoch;
    Json part(int a, int b, String state) => {
      'start': at(a),
      'end': at(b),
      'state': state,
    };
    final gaps = archiveGaps(
      [
        part(0, 5, 'complete'),
        part(1, 2, 'tail'),
        part(5, 10, 'damaged'),
        part(7, 9, 'writing'),
        part(10, 15, 'recovered'),
      ],
      start.add(const Duration(minutes: 2)),
      start.add(const Duration(minutes: 13)),
    );
    expect(gaps, ['2026-12-15 10:05:00.000 至 2026-12-15 10:10:00.000']);
  });

  testWidgets('320 宽放大文字下可核对留存、取消身份验证、验证后只删所选段', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 640);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final end = DateTime.now().millisecondsSinceEpoch - 1000;
    final clips = [
      {
        'id': 'tail',
        'state': 'tail',
        'start': end - 1000,
        'end': end,
        'group': 1,
        'part': 1,
        'samples': 16000,
        'session': 'synthetic',
        'bytes': 123,
      },
    ];
    var verified = false;
    final deleted = <String>[];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'status':
          return {'active': false};
        case 'clips':
          return clips;
        case 'stopPlayback':
          return null;
        case 'retention':
          return {'days': 0, 'mib': 0};
        case 'authenticate':
          expect(call.arguments['id'], 'tail');
          expect(call.arguments['kind'], 'monitor');
          return verified;
        case 'delete':
          deleted.add(call.arguments['id']);
          clips.clear();
          return null;
        default:
          throw PlatformException(code: 'unexpected');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    await t.pumpWidget(
      app(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(1.4),
          ),
          child: Archive(
            const {'device': 'd1'},
            Fixture(),
            device,
            false,
            () async {},
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    Future<void> tap(String title) async {
      final target = find.text(title);
      await t.ensureVisible(target);
      await t.pump(const Duration(milliseconds: 250));
      await t.tap(target);
      // 确认窗口打开时，底层录音库保持操作中指示。
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      await t.pump();
    }

    await tap('留存建议');
    expect(find.text('不限'), findsNWidgets(2));
    await tap('取消');
    await tap('验证删除');
    await tap('继续验证');
    expect(deleted, isEmpty);
    expect(find.text('身份验证未完成，未删除。'), findsOneWidget);
    verified = true;
    await tap('验证删除');
    await tap('继续验证');
    expect(deleted, ['tail']);
    expect(clips, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
