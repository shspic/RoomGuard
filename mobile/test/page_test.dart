import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:roomguard_monitor/main.dart';

Future<void> tap(WidgetTester tester, String value) async {
  final finder =
      (value == '本机确认配对'
              ? find.widgetWithText(FilledButton, value)
              : find.text(value))
          .hitTestable();
  expect(finder, findsOneWidget, reason: value);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> launch(WidgetTester tester, Size size, {double scale = 1}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(const RoomGuard());
  await tester.pumpAndSettle();
}

Future<void> start(WidgetTester tester) async {
  for (final step in ['本机确认配对', '确认配对', '授权麦克风', '模拟允许', '开启全天监测']) {
    await tap(tester, step);
  }
  for (var i = 0; i < 3; i++) {
    await tester.pump(const Duration(seconds: 1));
  }
  expect(find.text('全天监测中'), findsOneWidget);
}

void main() {
  for (final (width, height, scale) in [
    (320, 640, 1.0),
    (360, 800, 1.25),
    (390, 844, 1.0),
    (412, 915, 1.0),
    (390, 844, 1.5),
  ]) {
    testWidgets('$width×$height 字号倍率 $scale 两版正常显示，锁定后停止可点', (tester) async {
      await launch(
        tester,
        Size(width.toDouble(), height.toDouble()),
        scale: scale,
      );
      await start(tester);
      expect(find.text('停止监测').hitTestable(), findsOneWidget);
      await tap(tester, 'M2');
      expect(find.text('运行报告'), findsOneWidget);
      await tap(tester, '锁定管理页');
      expect(find.text('管理页已锁定'), findsOneWidget);
      expect(find.text('设置'), findsNothing);
      await tap(tester, '停止监测');
      await tap(tester, '取消');
      expect(find.text('停止监测').hitTestable(), findsOneWidget);
      await tap(tester, '验证解锁');
      await tap(tester, '模拟验证通过');
      expect(find.text('全天监测中'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('主动授权，取消配对与拒绝授权均保留当前步骤，离开后重新打开不自动启动', (tester) async {
    await launch(tester, const Size(390, 844));
    await tap(tester, '本机确认配对');
    await tap(tester, '取消');
    expect(find.text('等待本机配对'), findsOneWidget);
    await tap(tester, '本机确认配对');
    await tap(tester, '确认配对');
    await tap(tester, '授权麦克风');
    await tap(tester, '模拟拒绝');
    expect(find.text('需要麦克风权限'), findsOneWidget);
    expect(find.text('开启全天监测'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tap(tester, '授权麦克风');
    await tap(tester, '模拟允许');
    expect(find.text('准备就绪'), findsOneWidget);
    await tap(tester, '开启全天监测');
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(const RoomGuard());
    await tester.pumpAndSettle();
    expect(find.text('等待本机配对'), findsOneWidget);
    expect(find.text('停止监测'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('防误触保护下，模拟验证失败不能改设置、解锁或停止', (tester) async {
    await launch(tester, const Size(390, 844));
    await start(tester);
    await tap(tester, '设置');
    await tap(tester, '防误触保护');
    await tap(tester, '低干扰运行');
    await tap(tester, '模拟验证失败');
    await tap(tester, '完成');
    expect(find.text('低干扰运行 · 关'), findsOneWidget);
    await tap(tester, '锁定管理页');
    await tap(tester, '验证解锁');
    await tap(tester, '模拟验证失败');
    expect(find.text('管理页已锁定'), findsOneWidget);
    await tap(tester, '停止监测');
    await tap(tester, '确认停止');
    await tap(tester, '模拟验证失败');
    expect(find.text('停止监测'), findsOneWidget);
    await tap(tester, '停止监测');
    await tap(tester, '确认停止');
    await tap(tester, '模拟验证通过');
    expect(find.text('停止监测'), findsNothing);
    expect(find.text('管理页已锁定'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
