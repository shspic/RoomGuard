import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:roomguard_monitor/account_main.dart';
import 'package:roomguard_monitor/accounts/preview.dart';

const user = AccountPreview.sample;
String samplePassword() =>
    'temporary-${Random.secure().nextInt(1 << 30).toString().padLeft(10, '0')}';
void login(AccountPreview api) {
  api.send(user, Method.login);
  api.authenticate(user, Method.login, code: api.inbox!);
}

Device bind(AccountPreview api) {
  login(api);
  api.confirmHere(api.request('卧室', Role.monitor));
  return api.device!;
}

final rejected = throwsA(isA<Rejected>());

Future<void> tap(WidgetTester t, String label) async {
  final f = find.text(label);
  expect(f, findsOneWidget, reason: label);
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
  expect(t.takeException(), isNull, reason: label);
}

Future<AccountPreview> open(
  WidgetTester t, {
  double width = 390,
  double scale = 1,
}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = Size(width, width < 360 ? 640 : 844);
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  final api = AccountPreview();
  await t.pumpWidget(AccountApp(api));
  await t.pumpAndSettle();
  return api;
}

void main() {
  for (final id in ['owner@example.com', '+12025550168']) {
    test('注册、密码登录、改密、找回、登录码 $id', () {
      final api = AccountPreview(),
          first = samplePassword(),
          next = samplePassword(),
          reset = samplePassword();
      api.send(id, Method.register);
      final code = api.inbox!;
      expect(() => api.authenticate(id, Method.login, code: code), rejected);
      api.authenticate(id, Method.register, password: first, code: code);
      expect(api.signedIn, isFalse);
      expect(
        () =>
            api.authenticate(id, Method.register, password: first, code: code),
        rejected,
      );
      api.send(id, Method.register);
      expect(
        () => api.authenticate(
          id,
          Method.register,
          password: first,
          code: api.inbox!,
        ),
        rejected,
      );
      api.authenticate(id, Method.password, password: first);
      expect(() => api.change(next, first), rejected);
      api.change(first, next);
      expect(api.signedIn, isTrue);
      api.end();
      expect(
        () => api.authenticate(id, Method.password, password: first),
        rejected,
      );
      api.authenticate(id, Method.password, password: next);
      api.end();
      api.send(id, Method.login);
      expect(
        () => api.authenticate(
          id,
          Method.reset,
          password: reset,
          code: api.inbox!,
        ),
        rejected,
      );
      api.authenticate(id, Method.login, code: api.inbox!);
      api.end();
      api.send(id, Method.reset);
      api.authenticate(id, Method.reset, password: reset, code: api.inbox!);
      expect(api.signedIn, isFalse);
      expect(
        () => api.authenticate(id, Method.password, password: next),
        rejected,
      );
      api.authenticate(id, Method.password, password: reset);
      expect(api.events.any((v) => v.contains('登录失败')), isTrue);
    });
  }
  test('地址规范化、邀请码单次使用与普通空间隔离', () {
    expect(normalize(' X@EXAMPLE.COM ', phone: false), 'x@example.com');
    expect(normalize('13800000000', phone: true), '+8613800000000');
    expect(() => normalize('not-an-email', phone: false), rejected);
    final api = AccountPreview(), password = samplePassword();
    final device = bind(api);
    api.end();
    void register(String id) {
      api.send(id, Method.register);
      api.authenticate(
        id,
        Method.register,
        password: password,
        code: api.inbox!,
        invite: api.invitation,
      );
    }

    register('a@example.com');
    expect(() => register('b@example.com'), rejected);
    api.authenticate('a@example.com', Method.password, password: password);
    expect(api.device, isNull);
    expect(() => api.changeDevice(device, unbind: true), rejected);
    api.end();
    login(api);
    expect(api.device, same(device));
  });

  test('五次错码、到期与发送频率限制', () {
    var time = DateTime.utc(2026);
    final api = AccountPreview(clock: () => time);
    api.send(user, Method.login);
    for (int i = 0; i < 5; i++) {
      expect(() => api.authenticate(user, Method.login, code: 'x'), rejected);
    }
    expect(
      () => api.authenticate(user, Method.login, code: api.inbox!),
      rejected,
    );
    api.send(user, Method.login);
    time = time.add(const Duration(minutes: 5));
    expect(
      () => api.authenticate(user, Method.login, code: api.inbox!),
      rejected,
    );
    for (int i = 0; i < 4; i++) {
      api.send(user, Method.login);
    }
    expect(() => api.send(user, Method.login), rejected);
    time = time.add(const Duration(minutes: 10));
    login(api);
    expect(api.signedIn, isTrue);
  });

  test('取消、重发、过期、会话失效及已核销配对均不可复用', () {
    var time = DateTime.utc(2026);
    final api = AccountPreview(clock: () => time);
    Offer request() => api.request('备用机', Role.monitor);
    expect(request, rejected);
    login(api);
    final cancelled = request();
    api.cancelOffer();
    expect(() => api.confirmHere(cancelled), rejected);
    final replaced = request(), expired = request();
    expect(() => api.confirmHere(replaced), rejected);
    time = time.add(const Duration(minutes: 5));
    expect(() => api.confirmHere(expired), rejected);
    final stale = request();
    api.end(expired: true);
    login(api);
    expect(() => api.confirmHere(stale), rejected);
    final valid = request();
    api.confirmHere(valid);
    expect(() => api.confirmHere(valid), rejected);
    expect(api.device!.monitor.permitted, isFalse);
    expect(api.startHere, rejected);
  });

  test('运行时提交失败保留任务，确认后封存再切换，切回不重启', () {
    final api = AccountPreview();
    final device = bind(api), m = device.monitor;
    m.respondToPermission(true);
    api.startHere();
    m.advance(1);
    m.advance(2);
    api.failNext = true;
    expect(() => api.changeDevice(device, unbind: false), rejected);
    expect(m.writing, isTrue);
    expect(device.role, Role.monitor);
    expect(api.changeDevice(device, unbind: false), contains('模拟封存'));
    expect(device.role, Role.controller);
    expect(m.running, isFalse);
    expect(api.startHere, rejected);
    api.changeDevice(device, unbind: false);
    expect(m.running, isFalse);
    expect(m.permitted, isFalse);
    api.end();
    login(api);
    expect(api.active, isNull);
  });

  test('失效只保留本机停止，未登录不显示账户和封存时间', () {
    final api = AccountPreview();
    final item = bind(api);
    item.monitor.respondToPermission(true);
    api.startHere();
    item.monitor.advance(1);
    item.monitor.advance(1);
    api.end(expired: true);
    expect(api.device, isNull);
    expect(() => api.events, rejected);
    expect(api.active, same(item));
    expect(api.stopHere(), '已停止本机模拟任务。');
    login(api);
    expect(api.active, isNull);
  });

  for (final (width, scale) in [(320.0, 1.0), (390.0, 1.0), (412.0, 1.5)]) {
    testWidgets('手机表单、配对、切换与解绑 $width × $scale', (t) async {
      final api = await open(t, width: width, scale: scale);
      for (final step in ['填入样例账号', '登录', '申请本机配对', '取消']) {
        await tap(t, step);
      }
      expect(api.device, isNull);
      expect(find.text('主卧备用机'), findsOneWidget);
      for (final step in ['申请本机配对', '确认配对', '模拟授权麦克风', '取消']) {
        await tap(t, step);
      }
      expect(api.device!.monitor.permitted, isFalse);
      for (final step in ['模拟授权麦克风', '模拟允许', '开启模拟监测']) {
        await tap(t, step);
      }
      await t.pump(const Duration(seconds: 3));
      await tap(t, '切换到主控');
      await tap(t, '取消');
      expect(api.active, isNotNull);
      await tap(t, '切换到主控');
      await tap(t, '停止并切换');
      expect(api.active, isNull);
      expect(api.device!.role, Role.controller);
      await tap(t, '解除配对');
      await tap(t, '取消');
      expect(api.device, isNotNull);
      await tap(t, '解除配对');
      await tap(t, '确认解绑');
      expect(api.device, isNull);
      await tap(t, '账号安全');
      await tap(t, '退出全部会话');
      await tap(t, '取消');
      expect(api.signedIn, isTrue);
      await tap(t, '退出全部会话');
      await tap(t, '确认退出');
      expect(api.signedIn, isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('手机注册及失效重登，输入错误可以恢复', (t) async {
    final api = await open(t);
    final password = samplePassword();
    await tap(t, '手机号');
    await tap(t, '注册账号');
    Future<void> enter(String key, String value) =>
        t.enterText(find.byKey(ValueKey(key)), value);
    await enter('手机号码', '+12025550168');
    await tap(t, '获取验证码');
    await tap(t, '从收信盒填入');
    await enter('设置新密码', 'short');
    await tap(t, '确认注册');
    expect(find.textContaining('新密码需'), findsOneWidget);
    await enter('设置新密码', password);
    await tap(t, '确认注册');
    await enter('密码', password);
    await tap(t, '登录');
    expect(api.signedIn, isTrue);
    await tap(t, '主控');
    await tap(t, '申请本机配对');
    await tap(t, '确认配对');
    expect(api.device!.role, Role.controller);
    await t.tap(find.byTooltip('演示选项'));
    await t.pumpAndSettle();
    await tap(t, '模拟会话失效');
    expect(api.device, isNull);
    await tap(t, '手机号');
    await enter('手机号码', '+12025550168');
    await tap(t, '获取验证码');
    await tap(t, '从收信盒填入');
    await tap(t, '登录');
    expect(api.device!.role, Role.controller);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
