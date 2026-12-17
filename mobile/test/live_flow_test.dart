import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:roomguard_monitor/live/client.dart';
import 'package:roomguard_monitor/live/sign_in.dart';
import 'package:roomguard_monitor/live_main.dart';

/// 只信任本轮 Python 夹具生成的回环证书，正式应用使用系统信任库。
class TestNetwork extends HttpOverrides {
  TestNetwork(this.pem);
  final String pem;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final trust = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificatesBytes(utf8.encode(pem));
    return super.createHttpClient(trust);
  }
}

void main() {
  test('仅接受 HTTPS 来源，拒绝凭据、查询及跳转路径', () {
    for (final value in [
      'http://127.0.0.1',
      'https://user@example.org',
      'https://example.org/other',
      'https://example.org/?key=x',
    ]) {
      expect(() => serverOrigin(value), throwsA(isA<ApiError>()));
    }
    expect(
      serverOrigin('https://example.org:8443/'),
      'https://example.org:8443',
    );
  });
  final env = Platform.environment;
  final origin = env['RG_WIDGET_ORIGIN'];
  testWidgets('手机正式入口经 HTTPS 配对、启动确认、换角色、解绑和退出', (t) async {
    if (origin == null || !origin.startsWith('https://127.0.0.1:')) {
      fail('仅允许本轮回环地址');
    }
    final network = HttpOverrides.current;
    HttpOverrides.global = TestNetwork(env['RG_WIDGET_CERT']!);
    addTearDown(() {
      HttpOverrides.global = network;
    });
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    String? binding;
    bool recording = false;
    String? playing;
    final actions = <String>[];
    final mock =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    mock.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'origin':
          return origin;
        case 'installation':
          return env['RG_WIDGET_DEVICE'];
        case 'binding':
          return binding;
        case 'remember':
          binding = call.arguments['binding'];
          return null;
        case 'forget':
          binding = null;
          return null;
        case 'status':
          return {
            'active': recording,
            if (recording) 'session': 'synthetic-local',
            'mine': binding != null,
            'capture': recording ? 'capturing' : 'stopped',
            'writing': recording ? 'writing' : 'stopped',
            'playing': playing,
            if (recording)
              'reliable': DateTime.now().millisecondsSinceEpoch - 1000,
          };
        case 'start':
          actions.add('start');
          recording = true;
          return null;
        case 'stop':
          actions.add('stop');
          recording = false;
          return null;
        case 'mediaDetach':
          expect(call.arguments['session'], 'synthetic-local');
          return null;
        case 'mediaRead':
          fail('无人收听时不得读取音频');
        case 'clips':
          expect(call.arguments['device'], jsonDecode(binding!)['device_id']);
          expect(call.arguments['from'], lessThan(call.arguments['until']));
          final start = DateTime.now().millisecondsSinceEpoch - 15000;
          return [
            {
              'id': 'tail',
              'state': 'tail',
              'group': 1,
              'part': 1,
              'samples': 208123,
              'bytes': 78511,
              'start': start,
              'end': start + 13007,
              'session': '12345678-0000',
            },
            {
              'id': 'bad',
              'state': 'damaged',
              'group': 1,
              'part': 2,
              'samples': 0,
              'bytes': 5,
              'start': start + 13007,
              'end': start + 13007,
              'session': '12345678-0000',
            },
          ];
        case 'play':
          expect(recording, isFalse);
          expect(call.arguments['id'], 'tail');
          playing = call.arguments['id'];
          return null;
        case 'saveOrigin':
        case 'stopPlayback':
          playing = null;
          return null;
        default:
          throw PlatformException(code: 'unexpected');
      }
    });
    addTearDown(() => mock.setMockMethodCallHandler(bridge, null));
    Future<void> settle(String label, {bool interactive = true}) async {
      for (int i = 0; i < 120; i++) {
        await t.pump(const Duration(milliseconds: 20));
        if (find.textContaining(label).evaluate().isNotEmpty &&
            (!interactive ||
                find.byType(LinearProgressIndicator).evaluate().isEmpty)) {
          await t.pump(const Duration(milliseconds: 350));
          return;
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 35)),
        );
      }
      final notes = t
          .widgetList<Text>(find.byType(Text))
          .map((v) => v.data ?? '')
          .where((s) => s.contains('请') || s.contains('状态未知'));
      fail('等待 $label 超时。${notes.join(" ")}');
    }

    Future<void> tap(String label) async {
      final finder = find.text(label);
      expect(finder, findsOneWidget, reason: label);
      await t.ensureVisible(finder);
      await t.pump(const Duration(milliseconds: 200));
      await t.tap(finder);
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
    }

    await t.pumpWidget(const RoomGuardLive());
    await t.pump();
    await t.enterText(
      find.byKey(const ValueKey('邮箱地址')),
      env['RG_WIDGET_EMAIL']!,
    );
    await tap('验证码登录');
    await tap('获取验证码');
    await settle('请求已受理');
    expect(find.textContaining('秒后重发'), findsOneWidget);
    expect(find.textContaining('邮箱及垃圾邮件'), findsOneWidget);
    await tap('密码登录');
    expect(find.textContaining('秒后重发'), findsNothing);
    await t.enterText(
      find.byKey(const ValueKey('密码')),
      env['RG_WIDGET_PASSWORD']!,
    );
    await tap('登录');
    await settle('申请本机配对');
    await tap('申请本机配对');
    await settle('确认配对', interactive: false);
    await tap('取消');
    await settle('申请本机配对');
    expect(binding, isNull);
    await tap('申请本机配对');
    await settle('确认配对', interactive: false);
    await tap('确认配对');
    await settle('开启全天监测');
    expect(binding, isNotNull);
    expect(actions, isEmpty);
    await tap('开启全天监测');
    await tap('取消');
    await settle('开启全天监测');
    expect(actions, isEmpty);
    await tap('开启全天监测');
    await tap('在本机开启');
    await settle('停止本机监测');
    expect(actions, ['start']);
    await settle('允许在线收听');
    await tap('允许在线收听');
    await settle('允许本次传输', interactive: false);
    await tap('取消');
    await settle('在线传输未开启');
    await tap('允许在线收听');
    await settle('允许本次传输', interactive: false);
    await tap('允许本次传输');
    await settle('在线待听');
    await tap('关闭在线传输');
    await settle('在线传输未开启');
    expect(recording, isTrue);
    expect(actions, ['start']);
    await settle('切换到主控');
    await tap('切换到主控');
    await settle('停止并继续', interactive: false);
    await tap('取消');
    await settle('切换到主控');
    expect(recording, isTrue);
    await tap('切换到主控');
    await settle('停止并继续', interactive: false);
    await tap('停止并继续');
    await settle('切换到监测端');
    expect(actions, ['start', 'stop']);
    await tap('切换到监测端');
    await settle('确认', interactive: false);
    await tap('确认');
    await settle('开启全天监测');
    expect(recording, isFalse);
    await tap('本机录音');
    await settle('回放本段');
    expect(find.textContaining('13.008 秒'), findsOneWidget);
    expect(find.textContaining('损坏或无有效数据'), findsOneWidget);
    await tap('回放本段');
    await settle('停止播放');
    expect(playing, 'tail');
    expect(find.byTooltip('返回'), findsOneWidget);
    await t.tap(find.byTooltip('返回'));
    await t.pumpAndSettle();
    expect(playing, isNull);
    await settle('解除配对');
    await tap('解除配对');
    await settle('确认', interactive: false);
    await tap('确认');
    await settle('申请本机配对');
    expect(binding, isNull);
    await tap('账号安全');
    await settle('退出全部会话');
    await tap('退出全部会话');
    await settle('确认退出', interactive: false);
    await tap('确认退出');
    await settle('登录 RoomGuard');
    expect(actions, ['start', 'stop']);
    await t.pumpWidget(const SizedBox.shrink());
  }, skip: origin == null);
}
