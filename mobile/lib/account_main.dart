import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'accounts/forms.dart';
import 'accounts/preview.dart';
import 'accounts/device.dart';
import 'theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb) {
    final font = FontLoader('PreviewCN')
      ..addFont(rootBundle.load('preview-cn.ttf'));
    await font.load();
    WidgetsBinding.instance.ensureSemantics();
  }
  runApp(AccountApp(AccountPreview()));
}

class AccountApp extends StatefulWidget {
  const AccountApp(this.api, {super.key});
  final AccountPreview api;
  @override
  State<AccountApp> createState() => _AccountAppState();
}

class _AccountAppState extends State<AccountApp> {
  bool dark = false;
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'RoomGuard 账号与配对演示',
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
    home: _Home(widget.api, () => setState(() => dark = !dark)),
  );
}

class _Home extends StatefulWidget {
  const _Home(this.api, this.toggle);
  final AccountPreview api;
  final VoidCallback toggle;
  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  AccountPreview get api => widget.api;
  int tab = 0;
  String message = '';
  bool warning = false;
  late final Timer tick;
  final scroll = ScrollController();
  @override
  void initState() {
    super.initState();
    tick = Timer.periodic(
      const Duration(seconds: 1),
      (_) => api.active?.monitor.advance(1),
    );
  }

  @override
  void dispose() {
    tick.cancel();
    scroll.dispose();
    super.dispose();
  }

  void submit(String Function() operation) {
    final before = (api.signedIn, api.device, tab);
    setState(() {
      warning = false;
      try {
        message = operation();
      } on Rejected catch (e) {
        message = e.message;
        warning = true;
      }
      if (!api.signedIn) tab = 0;
    });
    if (before != (api.signedIn, api.device, tab) && scroll.hasClients) {
      scroll.jumpTo(0);
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  Future<void> logout() async {
    if (await ask(
          context,
          '退出全部会话？',
          '包括本机在内的所有设备都要重新登录。收听和控制权限失效，运行中的本机模拟任务可在停止入口结束。',
          '确认退出',
        ) &&
        mounted) {
      submit(() {
        api.end();
        return '已退出全部会话，请重新登录。';
      });
    }
  }

  void scenario(String action) {
    submit(() {
      if (action == 'expire') {
        api.end(expired: true);
        return '会话已失效，请重新登录。';
      }
      api.failNext = !api.failNext;
      return api.failNext ? '下次提交模拟断网，可在菜单取消。' : '已取消模拟断网。';
    });
  }

  @override
  Widget build(BuildContext context) {
    final signed = api.signedIn;
    final active = api.active;
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 6, 4),
              child: Row(
                children: [
                  CustomPaint(
                    size: const Size(29, 31),
                    painter: Logo(context.green),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'RoomGuard',
                      style: type(18, context.ink, FontWeight.w700),
                    ),
                  ),
                  IconButton(
                    tooltip: context.dark ? '浅色模式' : '深色模式',
                    onPressed: widget.toggle,
                    icon: Icon(
                      context.dark
                          ? Icons.light_mode_outlined
                          : Icons.dark_mode_outlined,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '演示选项',
                    onSelected: scenario,
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'network',
                        child: Text(api.failNext ? '取消模拟断网' : '模拟下次断网'),
                      ),
                      if (signed)
                        const PopupMenuItem(
                          value: 'expire',
                          child: Text('模拟会话失效'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (message.isNotEmpty)
              Semantics(
                liveRegion: true,
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 14),
                  padding: const EdgeInsets.only(left: 12),
                  decoration: BoxDecoration(
                    color: warning ? context.sand : context.mint,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          message,
                          style: type(
                            14,
                            warning ? context.amber : context.green,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '关闭提示',
                        onPressed: () => setState(() => message = ''),
                        icon: const Icon(Icons.close_rounded, size: 18),
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                child: signed
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            '本地演示  ·  ${api.label}',
                            style: type(14, context.sub),
                          ),
                          const SizedBox(height: 12),
                          Choices(
                            const ['设备管理', '账号安全'],
                            tab,
                            (i) => submit(() {
                              tab = i;
                              return '';
                            }),
                          ),
                          const SizedBox(height: 14),
                          if (tab == 1)
                            SecurityForm(api, submit, logout)
                          else if (api.device == null)
                            PairHere(api, submit)
                          else
                            DevicePanel(api, submit),
                        ],
                      )
                    : SignIn(api, submit),
              ),
            ),
            if (active != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
                child: ActionButton(
                  '停止本机模拟监测',
                  Icons.stop_rounded,
                  () => submit(api.stopHere),
                  stop: true,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
