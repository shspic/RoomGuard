import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'dashboard.dart';
import 'monitor.dart';
import 'panels.dart';
import 'theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb) {
    // 电脑预览从回环服务读取 Windows 本机中文字体，Android 使用系统字体。
    final font = FontLoader('PreviewCN')
      ..addFont(rootBundle.load('preview-cn.ttf'));
    await font.load();
    WidgetsBinding.instance.ensureSemantics();
  }
  runApp(const RoomGuard());
}

class RoomGuard extends StatefulWidget {
  const RoomGuard({super.key});
  @override
  State<RoomGuard> createState() => _RoomGuardState();
}

class _RoomGuardState extends State<RoomGuard> {
  bool dark = false;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'RoomGuard 监测演示',
    debugShowCheckedModeBanner: false,
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: roomTheme(false),
    darkTheme: roomTheme(true),
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    builder: (context, child) => ColoredBox(
      color: context.dark ? const Color(0xff071014) : const Color(0xffdfe9e9),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: child,
        ),
      ),
    ),
    home: MonitorPage(toggleTheme: () => setState(() => dark = !dark)),
  );
}

class MonitorPage extends StatefulWidget {
  const MonitorPage({super.key, required this.toggleTheme});
  final VoidCallback toggleTheme;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage> {
  final m = Monitor();
  bool timeline = false;
  late final Timer ticker;
  int tick = 0;

  @override
  void initState() {
    super.initState();
    ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
      m.advance(timer.tick - tick);
      tick = timer.tick;
    });
  }

  @override
  void dispose() {
    ticker.cancel();
    m.dispose();
    super.dispose();
  }

  Future<void> advanceStep() async {
    if (!m.paired) {
      final ok = await question(
        context,
        title: '在本机确认配对',
        detail: '将这部「主卧备用机」与本人示例账号的 Windows 主控配对。配对后仍需单独授权并手动开启监测。',
        accept: '确认配对',
      );
      if (mounted && ok == true) m.confirmPairing();
    } else if (!m.permitted) {
      final ok = await question(
        context,
        title: '麦克风授权演示',
        detail: '仅用于预览授权流程，不申请系统权限。允许后仍需在本机手动开启全天监测。',
        accept: '模拟允许',
        cancel: '模拟拒绝',
      );
      if (mounted && ok != null) {
        m.respondToPermission(ok);
        if (!ok) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('已拒绝授权，麦克风未启动。'),
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
    } else {
      m.beginLocally();
    }
  }

  Future<void> stop() async {
    final ok = await question(
      context,
      title: '停止全天监测？',
      detail: m.full || m.interrupted
          ? '本机将停止采集和实时传输。保留最后可靠写入时间，故障期间的内容无法确认。'
          : '将结束本机采集和实时传输，保留已写入的部分。再次开启需在本机操作。',
      accept: '确认停止',
      stop: true,
    );
    if (!mounted || ok != true) return;
    final protect = m.protected;
    if (protect && !await verify(context, '停止监测')) return;
    if (mounted) m.stopLocally(verified: protect);
  }

  Future<void> unlock() async {
    final ok = await verify(context, '解锁管理页');
    if (mounted) m.unlock(verified: ok);
  }

  Widget controls(BuildContext context) {
    final (label, icon) = !m.paired
        ? ('本机确认配对', Icons.phonelink_setup_rounded)
        : !m.permitted
        ? ('授权麦克风', Icons.mic_none_rounded)
        : ('开启全天监测', Icons.play_arrow_rounded);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context.paper,
        border: Border(top: BorderSide(color: context.line)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 14),
          child: Row(
            children: [
              if (m.locked)
                Expanded(
                  child: ActionButton(
                    '验证解锁',
                    Icons.lock_open_rounded,
                    unlock,
                    secondary: true,
                  ),
                )
              else if (m.paired)
                Expanded(
                  flex: 2,
                  child: ActionButton(
                    '设置',
                    Icons.tune_rounded,
                    () => showSettings(context, m),
                    secondary: true,
                  ),
                ),
              if (m.running || !m.locked) ...[
                if (m.paired) const SizedBox(width: 10),
                Expanded(
                  flex: m.locked ? 1 : 3,
                  child: m.running
                      ? ActionButton(
                          '停止监测',
                          Icons.stop_rounded,
                          stop,
                          stop: true,
                        )
                      : ActionButton(label, icon, advanceStep),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget header(BuildContext context) {
    final large = MediaQuery.textScalerOf(context).scale(16) > 19;
    return ColoredBox(
      color: context.paper,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 5, 6, 4),
              child: Row(
                children: [
                  CustomPaint(
                    size: const Size(28, 30),
                    painter: Logo(context.green),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'RoomGuard',
                        style: type(
                          19,
                          context.ink,
                          FontWeight.w800,
                        ).copyWith(letterSpacing: -.8),
                      ),
                    ),
                  ),
                  if (!m.locked) ...[
                    const SizedBox(width: 8),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: Theme.of(context).scaffoldBackgroundColor,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          for (final second in [false, true])
                            Semantics(
                              selected: timeline == second,
                              child: TextButton(
                                onPressed: () =>
                                    setState(() => timeline = second),
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(44, 38),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                  ),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  foregroundColor: timeline == second
                                      ? context.green
                                      : context.sub,
                                  backgroundColor: timeline == second
                                      ? context.mint
                                      : Colors.transparent,
                                ),
                                child: Text(
                                  second ? 'M2' : 'M1',
                                  style: TextStyle(
                                    fontSize: large ? 12 : 14,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      onPressed: widget.toggleTheme,
                      tooltip: context.dark ? '切换浅色' : '切换深色',
                      icon: Icon(
                        context.dark
                            ? Icons.light_mode_outlined
                            : Icons.dark_mode_outlined,
                        color: context.sub,
                        size: 21,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Material(
              color: context.sand,
              child: InkWell(
                onTap: () => scenarios(context, m),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.science_outlined,
                        size: 17,
                        color: context.amber,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '模拟监测 · 不会录音',
                          style: type(13, context.amber, FontWeight.w500),
                        ),
                      ),
                      Text(
                        '演示场景',
                        style: type(13, context.amber, FontWeight.w600),
                      ),
                      Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: context.amber,
                        size: 18,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: m,
    builder: (context, _) => Scaffold(
      bottomNavigationBar: controls(context),
      body: Column(
        children: [
          header(context),
          Expanded(
            child: SafeArea(
              top: false,
              bottom: false,
              child: ListView(
                key: ValueKey(m.locked),
                padding: const EdgeInsets.fromLTRB(18, 18, 18, 20),
                children: [
                  if (m.locked)
                    LockedSummary(m)
                  else ...[
                    Overview(m, timeline: timeline, onLock: m.lockLocally),
                    if (m.paired)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Wrap(
                          spacing: 12,
                          runSpacing: 6,
                          children: [
                            for (final key in [
                              Setting.quiet,
                              Setting.protectedStop,
                            ])
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    settings[key]!.$3,
                                    color: m.enabled(key)
                                        ? context.green
                                        : context.sub,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '${settings[key]!.$1} · ${m.enabled(key) ? "开" : "关"}',
                                    style: type(
                                      12,
                                      m.enabled(key)
                                          ? context.green
                                          : context.sub,
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
