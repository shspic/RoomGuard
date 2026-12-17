import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../theme.dart';
import 'preview.dart';

typedef Submit = void Function(String Function() operation);

Widget field(
  String label,
  TextEditingController input, {
  bool secret = false,
  bool code = false,
  TextInputType? keyboard,
  String? hint,
  ValueChanged<String>? changed,
  int? limit,
}) => TextField(
  key: ValueKey(label),
  controller: input,
  obscureText: secret,
  autocorrect: false,
  enableSuggestions: false,
  autofillHints: null,
  keyboardType: code ? TextInputType.number : keyboard,
  onChanged: changed,
  inputFormatters: [
    if (code) FilteringTextInputFormatter.digitsOnly,
    LengthLimitingTextInputFormatter(code ? 6 : limit ?? (secret ? 128 : 254)),
  ],
  decoration: InputDecoration(
    labelText: label,
    hintText: hint,
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
  ),
);

class Choices extends StatelessWidget {
  const Choices(this.labels, this.selected, this.choose, {super.key});
  final List<String> labels;
  final int selected;
  final ValueChanged<int> choose;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      for (final (index, label) in labels.indexed)
        Expanded(
          child: Semantics(
            selected: index == selected,
            child: TextButton(
              style: TextButton.styleFrom(
                backgroundColor: index == selected ? context.mint : null,
                foregroundColor: index == selected
                    ? context.green
                    : context.sub,
                minimumSize: const Size(0, 46),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => choose(index),
              child: Text(label),
            ),
          ),
        ),
    ],
  );
}

class SignIn extends StatefulWidget {
  const SignIn(this.api, this.submit, {super.key});
  final AccountPreview api;
  final Submit submit;
  @override
  State<SignIn> createState() => _SignInState();
}

class _SignInState extends State<SignIn> {
  final address = TextEditingController();
  final password = TextEditingController();
  final code = TextEditingController();
  final invite = TextEditingController();
  Method method = Method.login;
  bool phone = false;
  bool get login => method == Method.login || method == Method.password;
  String get id => normalize(address.text, phone: phone);
  void change(Method value, {bool? mobile}) {
    password.clear();
    code.clear();
    invite.clear();
    widget.api.clearCode();
    if (mobile != null && mobile != phone) address.clear();
    phone = mobile ?? phone;
    method = value;
  }

  void switchTo(Method value, {bool? mobile}) => widget.submit(() {
    change(value, mobile: mobile);
    return '';
  });

  void sample() => widget.submit(() {
    change(Method.login, mobile: false);
    address.text = AccountPreview.sample;
    widget.api.send(id, method);
    code.text = widget.api.inbox!;
    return '已填入样例账号和临时登录码，请点击登录。';
  });
  void send() => widget.submit(() {
    widget.api.send(id, method);
    code.clear();
    return '已放入演示收信盒，5 分钟内有效。';
  });
  void submit() => widget.submit(() {
    widget.api.authenticate(
      id,
      method,
      password: password.text,
      code: code.text,
      invite: invite.text,
    );
    final message = login
        ? ''
        : method == Method.reset
        ? '已重置，旧会话失效。请重新登录。'
        : '注册成功，请使用新密码登录。';
    change(Method.password);
    return message;
  });

  @override
  void dispose() {
    for (final c in [address, password, code, invite]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          login
              ? '登录 RoomGuard'
              : method == Method.reset
              ? '找回密码'
              : '注册账号',
          style: type(24, context.ink, FontWeight.w700),
        ),
        const SizedBox(height: 6),
        Text('仅本机演示，不发送短信或邮件。请勿输入真实资料。', style: type(14, context.sub)),
        const SizedBox(height: 18),
        Surface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Choices(
                const ['邮箱', '手机号'],
                phone ? 1 : 0,
                (i) => switchTo(method, mobile: i == 1),
              ),
              const SizedBox(height: 16),
              field(
                phone ? '手机号码' : '邮箱地址',
                address,
                keyboard: phone
                    ? TextInputType.phone
                    : TextInputType.emailAddress,
                changed: (_) {
                  if (api.inbox != null || code.text.isNotEmpty) {
                    widget.submit(() {
                      api.clearCode();
                      code.clear();
                      return '';
                    });
                  }
                },
              ),
              if (method != Method.password) ...[
                const SizedBox(height: 16),
                field(
                  method == Method.login
                      ? '登录验证码'
                      : method == Method.register
                      ? '注册验证码'
                      : '找回专用验证码',
                  code,
                  code: true,
                  hint: '6 位数字',
                ),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    TextButton(
                      onPressed: send,
                      child: Text(api.inbox == null ? '获取验证码' : '重新获取'),
                    ),
                    if (api.inbox != null)
                      TextButton(
                        onPressed: () {
                          code.text = api.inbox!;
                        },
                        child: const Text('从收信盒填入'),
                      ),
                  ],
                ),
              ],
              if (method != Method.login) ...[
                const SizedBox(height: 14),
                field(login ? '密码' : '设置新密码', password, secret: true),
                if (!login)
                  Text('请使用 15 至 128 个字符。', style: type(13, context.sub)),
              ],
              if (method == Method.register) ...[
                const SizedBox(height: 14),
                field('邀请码（选填）', invite, limit: 100),
                TextButton(
                  onPressed: () {
                    invite.text = api.invitation;
                  },
                  child: const Text('填入一次性样例邀请码'),
                ),
              ],
              const SizedBox(height: 12),
              ActionButton(
                login
                    ? '登录'
                    : method == Method.register
                    ? '确认注册'
                    : '重置密码',
                Icons.arrow_forward_rounded,
                submit,
              ),
              if (login)
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    TextButton(
                      onPressed: () => switchTo(
                        method == Method.login ? Method.password : Method.login,
                      ),
                      child: Text(method == Method.login ? '密码登录' : '验证码登录'),
                    ),
                    TextButton(
                      onPressed: () => switchTo(Method.reset),
                      child: const Text('忘记密码'),
                    ),
                  ],
                ),
              TextButton(
                onPressed: () =>
                    switchTo(login ? Method.register : Method.login),
                child: Text(login ? '注册账号' : '返回登录'),
              ),
            ],
          ),
        ),
        if (login) ...[
          const SizedBox(height: 16),
          ActionButton(
            '填入样例账号',
            Icons.person_outline_rounded,
            sample,
            secondary: true,
          ),
        ],
      ],
    );
  }
}

class SecurityForm extends StatefulWidget {
  const SecurityForm(this.api, this.submit, this.logout, {super.key});
  final AccountPreview api;
  final Submit submit;
  final VoidCallback logout;
  @override
  State<SecurityForm> createState() => _SecurityFormState();
}

class _SecurityFormState extends State<SecurityForm> {
  final current = TextEditingController(), next = TextEditingController();
  @override
  void dispose() {
    current.dispose();
    next.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Surface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('修改密码', style: type(18, context.ink, FontWeight.w700)),
            const SizedBox(height: 16),
            field('当前密码', current, secret: true),
            const SizedBox(height: 16),
            field('新密码', next, secret: true),
            const SizedBox(height: 8),
            Text(
              '新密码为 15 至 128 个字符。改密后只保留当前登录。样例账号请先在登录页找回密码。',
              style: type(13, context.sub),
            ),
            const SizedBox(height: 16),
            ActionButton(
              '保存新密码',
              Icons.check_rounded,
              () => widget.submit(() {
                widget.api.change(current.text, next.text);
                current.clear();
                next.clear();
                return '密码已更新，其他会话已撤销（模拟）。';
              }),
            ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      Surface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('最近安全记录', style: type(17, context.ink, FontWeight.w600)),
            for (final event in widget.api.events.take(5))
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(event, style: type(13, context.sub)),
              ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      ActionButton('退出全部会话', Icons.logout_rounded, widget.logout, stop: true),
    ],
  );
}
