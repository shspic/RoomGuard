import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../shared_inputs.dart' show Choices, field;
import '../theme.dart';
import 'client.dart';

const bridge = MethodChannel('com.roomguard.monitor/local');

class SignIn extends StatefulWidget {
  const SignIn(this.connected, {super.key});
  final void Function(RoomClient client, Json profile) connected;
  @override
  State<SignIn> createState() => _SignInState();
}

class _SignInState extends State<SignIn> {
  static const endpoint = String.fromEnvironment('ROOMGUARD_ORIGIN');
  final host = TextEditingController(text: endpoint);
  final address = TextEditingController();
  final password = TextEditingController();
  final code = TextEditingController();
  final invitation = TextEditingController();
  var mode = 'password';
  var channel = 'email';
  bool busy = false;
  Timer? resendTimer;
  int remaining = 0;
  bool get login => mode == 'password' || mode == 'login';
  RoomClient? api;
  String message = '';
  @override
  void initState() {
    super.initState();
    if (endpoint.isNotEmpty) return;
    bridge
        .invokeMethod<String>('origin')
        .then((value) {
          if (mounted && host.text.isEmpty && value != null) host.text = value;
        })
        .catchError((_) {});
  }

  void countDown() {
    resendTimer?.cancel();
    remaining = 60;
    final clock = Stopwatch()..start();
    resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final seconds = 60 - clock.elapsed.inSeconds;
      if (seconds <= 0) timer.cancel();
      if (mounted) setState(() => remaining = seconds > 0 ? seconds : 0);
    });
  }

  void change(String next) {
    resendTimer?.cancel();
    setState(() {
      remaining = 0;
      mode = next;
      message = '';
      code.clear();
      password.clear();
      invitation.clear();
      api?.clearChallenge();
    });
  }

  @override
  void dispose() {
    resendTimer?.cancel();
    api?.close();
    for (final c in [host, address, password, code, invitation]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> submit({bool send = false}) async {
    if (busy || (send && remaining > 0)) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      busy = true;
      message = '';
    });
    try {
      final url = serverOrigin(host.text);
      if (address.text.trim().isEmpty) throw ApiError('address', '请输入手机号或邮箱。');
      if (api == null || api!.origin != url) {
        api?.close();
        final id = await bridge.invokeMethod<String>('installation');
        if (!mounted) return;
        api = RoomClient(url, id!);
      }
      final service = api!;
      if (send) {
        await service.send(channel, address.text.trim(), mode);
        if (!mounted || api != service) return;
        code.clear();
        countDown();
        final inbox = channel == 'email' ? '邮箱及垃圾邮件' : '手机短信';
        message = '请求已受理。请查看$inbox，验证码 5 分钟内有效。';
      } else {
        if (!login && password.text.runes.length < 15) {
          throw ApiError('password', '新密码需 15 至 128 个字符。');
        }
        await service.authenticate(
          channel,
          address.text.trim(),
          mode,
          password: password.text,
          code: code.text,
          invite: invitation.text,
        );
        if (!mounted) return;
        password.clear();
        code.clear();
        invitation.clear();
        if (login) {
          final profile = await service.me();
          await bridge.invokeMethod<void>('saveOrigin', url);
          if (!mounted) return;
          api = null;
          widget.connected(service, profile);
        } else {
          final resetting = mode == 'reset';
          change('password');
          message = resetting ? '密码已重置，请重新登录。' : '注册成功，请用新密码登录。';
        }
      }
    } on ApiError catch (e) {
      message = e.message;
    } catch (_) {
      message = '无法读取本机身份，请检查设备存储。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: busy,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          login
              ? '登录 RoomGuard'
              : mode == 'register'
              ? '注册账号'
              : '找回密码',
          style: type(24, context.ink, FontWeight.w700),
        ),
        const SizedBox(height: 8),
        Text(
          endpoint.isEmpty
              ? '请确认是本人信任的 HTTPS 服务。切换服务地址后需重新输入凭据。'
              : '指定服务 · $endpoint',
          style: type(14, context.sub),
        ),
        const SizedBox(height: 16),
        Surface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (endpoint.isEmpty)
                field(
                  'HTTPS 服务地址',
                  host,
                  keyboard: TextInputType.url,
                  hint: 'https://…',
                  changed: (_) {
                    api?.close();
                    api = null;
                    change(mode);
                  },
                ),
              const SizedBox(height: 12),
              Choices(const ['邮箱', '手机号'], channel == 'email' ? 0 : 1, (i) {
                final selected = i == 0 ? 'email' : 'phone';
                if (selected != channel) {
                  channel = selected;
                  address.clear();
                  change(mode);
                }
              }),
              const SizedBox(height: 14),
              field(
                channel == 'phone' ? '手机号码' : '邮箱地址',
                address,
                keyboard: channel == 'phone'
                    ? TextInputType.phone
                    : TextInputType.emailAddress,
                changed: (_) {
                  if (api?.challenge != null || code.text.isNotEmpty) {
                    change(mode);
                  }
                },
              ),
              if (mode != 'password') ...[
                const SizedBox(height: 14),
                field(
                  mode == 'register'
                      ? '注册验证码'
                      : mode == 'login'
                      ? '登录验证码'
                      : '找回专用验证码',
                  code,
                  code: true,
                ),
                TextButton(
                  onPressed: remaining > 0 ? null : () => submit(send: true),
                  child: Text(
                    remaining > 0
                        ? '$remaining 秒后重发'
                        : api?.challenge == null
                        ? '获取验证码'
                        : '重新获取',
                  ),
                ),
              ],
              if (mode != 'login') ...[
                const SizedBox(height: 14),
                field(
                  login ? '密码' : '设置新密码',
                  password,
                  secret: true,
                  hint: login ? null : '15 至 128 个字符',
                ),
              ],
              if (mode == 'register') ...[
                const SizedBox(height: 14),
                field('邀请码（选填）', invitation, limit: 100),
              ],
              if (message.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(message, style: type(14, context.amber)),
                ),
              const SizedBox(height: 16),
              ActionButton(
                busy
                    ? '请求中…'
                    : login
                    ? '登录'
                    : mode == 'register'
                    ? '确认注册'
                    : '重置密码',
                Icons.arrow_forward_rounded,
                () => submit(),
              ),
              if (login)
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    TextButton(
                      onPressed: () =>
                          change(mode == 'login' ? 'password' : 'login'),
                      child: Text(mode == 'login' ? '密码登录' : '验证码登录'),
                    ),
                    TextButton(
                      onPressed: () => change('reset'),
                      child: const Text('忘记密码'),
                    ),
                  ],
                ),
              TextButton(
                onPressed: () => change(login ? 'register' : 'password'),
                child: Text(login ? '注册账号' : '返回登录'),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}
