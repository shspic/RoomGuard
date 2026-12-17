import 'dart:math';

import '../monitor.dart';

enum Method { login, password, register, reset }

enum Role {
  monitor('监测端'),
  controller('主控');

  const Role(this.label);
  final String label;
  Role get other => this == Role.monitor ? Role.controller : Role.monitor;
}

class Rejected implements Exception {
  Rejected(this.message);
  final String message;
}

class Offer {
  Offer(this.name, this.role, this.expires);
  final String name;
  final Role role;
  final DateTime expires;
}

class Device {
  Device(this.name, this.role) {
    monitor.confirmPairing();
  }
  final String name;
  Role role;
  final monitor = Monitor();
}

class _Proof {
  _Proof(this.address, this.method, this.expires, this.code);
  final String address;
  final Method method;
  final DateTime expires;
  final String code;
  int attempts = 0;
}

String normalize(String value, {required bool phone}) {
  var id = value.trim().toLowerCase();
  if (phone) {
    if (RegExp(r'^1[3-9][0-9]{9}$').hasMatch(id)) id = '+86$id';
    if (!RegExp(r'^\+[1-9][0-9]{7,14}$').hasMatch(id)) {
      throw Rejected('请输入 11 位大陆手机号或带国际区号的号码。');
    }
  } else if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(id) ||
      id.length > 254) {
    throw Rejected('请检查邮箱格式，例如 room@example.com。');
  }
  return id;
}

void _checkPassword(String input) {
  if (input.runes.length < 15 || input.runes.length > 128) {
    throw Rejected('新密码需为 15 至 128 个字符。');
  }
}

/// 受控演示，不发起网络请求，不把输入、验证码或配对证明写入磁盘。
class AccountPreview {
  AccountPreview({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;
  static const sample = 'room@example.com';
  final DateTime Function() _clock;
  final _passwords = <String, String?>{sample: null};
  final _devices = <String, Device>{};
  final _events = <String, List<String>>{};
  final _sent = <String, List<DateTime>>{};
  final _random = Random.secure();
  late final invitation = _random.nextInt(1 << 30).toRadixString(36);
  bool _used = false;
  _Proof? _proof;
  Offer? _pending;
  String? _session;
  bool failNext = false;

  String? get inbox => _proof?.code;
  bool get signedIn => _session != null;
  String get label {
    final id = _owner;
    return id.contains('@')
        ? '${id[0]}•••@${id.split('@').last}'
        : '•••• ${id.substring(id.length - 4)}';
  }

  Device? get device => _devices[_session];
  Device? get active {
    for (final item in _devices.values) {
      if (item.monitor.running) return item;
    }
    return null;
  }

  List<String> get events =>
      List.unmodifiable(_events[_owner] ?? const <String>[]);
  String get _owner => _session ?? (throw Rejected('会话已失效，请重新登录。'));
  void _event(String id, String kind) {
    final at = _clock().toLocal().toString().substring(0, 19);
    (_events[id] ??= []).insert(0, '$kind  ·  $at');
  }

  void _guard() {
    if (failNext) {
      failNext = false;
      throw Rejected('连接失败，本次未提交。请重试。');
    }
  }

  void clearCode() => _proof = null;
  void send(String id, Method method) {
    _guard();
    final now = _clock();
    final times = _sent[id] ??= [];
    times.removeWhere((t) => now.difference(t).inMinutes >= 10);
    if (times.length >= 6) throw Rejected('操作频繁，请在 10 分钟后重试。');
    times.add(now);
    _proof = _Proof(
      id,
      method,
      now.add(const Duration(minutes: 5)),
      _random.nextInt(1000000).toString().padLeft(6, '0'),
    );
  }

  void authenticate(
    String id,
    Method method, {
    String password = '',
    String code = '',
    String invite = '',
  }) {
    _guard();
    if (method == Method.register || method == Method.reset) {
      _checkPassword(password);
    }
    if (method != Method.password) {
      final proof = _proof;
      if (proof == null ||
          proof.address != id ||
          proof.method != method ||
          !_clock().isBefore(proof.expires) ||
          proof.attempts >= 5) {
        throw Rejected('验证码失效，请重新获取本次操作的验证码。');
      }
      if (proof.code != code) {
        proof.attempts++;
        throw Rejected(
          proof.attempts >= 5 ? '错误次数已达上限，请重新获取。' : '验证码有误，请核对后重试。',
        );
      }
    }
    final exists = _passwords.containsKey(id);
    if (method == Method.register) {
      if (exists) throw Rejected('无法重复注册，请登录或找回密码。');
      if (invite.trim().isNotEmpty) {
        if (invite.trim() != invitation || _used) {
          throw Rejected('邀请码无效或已使用，可留空后重试。');
        }
        _used = true;
      }
      _passwords[id] = password;
    } else {
      if (!exists ||
          (method == Method.password &&
              (password.isEmpty || password != _passwords[id]))) {
        if (exists) _event(id, '登录失败');
        throw Rejected('验证失败，请核对账号和登录方式。');
      }
      if (method == Method.reset) {
        _passwords[id] = password;
        _session = null;
      } else {
        _session = id;
        _event(id, '本机登录');
      }
    }
    clearCode();
    _pending = null;
  }

  void change(String current, String next) {
    _guard();
    if (current.isEmpty || _passwords[_owner] != current) {
      throw Rejected('当前密码不正确。样例账号可先找回密码。');
    }
    _checkPassword(next);
    _passwords[_owner] = next;
    _pending = null;
    _event(_owner, '修改密码');
  }

  void end({bool expired = false}) {
    if (!expired) _guard();
    _session = null;
    _pending = null;
    failNext = false;
    clearCode();
  }

  Offer request(String name, Role role) {
    _guard();
    if (!signedIn || device != null) throw Rejected('请检查登录及当前配对状态。');
    name = name.trim();
    if (name.isEmpty ||
        name.runes.length > 64 ||
        RegExp(r'[\x00-\x1F\x7F]').hasMatch(name)) {
      throw Rejected('请填写 1 至 64 个字符的设备名称。');
    }
    return _pending = Offer(
      name,
      role,
      _clock().add(const Duration(minutes: 5)),
    );
  }

  void cancelOffer() => _pending = null;
  void confirmHere(Offer offer) {
    _guard();
    if (!signedIn ||
        !identical(offer, _pending) ||
        device != null ||
        !_clock().isBefore(offer.expires)) {
      throw Rejected('配对申请已失效，请在本机重新申请。');
    }
    _pending = null;
    _devices[_owner] = Device(offer.name, offer.role);
    _event(_owner, '本机确认配对');
  }

  void startHere() {
    final item = device;
    if (item == null || item.role != Role.monitor || !item.monitor.permitted) {
      throw Rejected('请先在本机完成配对和授权。');
    }
    if (active != null) throw Rejected('本机已有任务，请先停止。');
    item.monitor.beginLocally();
  }

  String stopHere() {
    final m = active?.monitor;
    if (m == null) return '当前没有运行中的任务。';
    final writing = m.writing;
    m.stopLocally(verified: false);
    if (m.running) throw Rejected('未能停止，请先在本机验证。');
    if (device?.monitor != m) return '已停止本机模拟任务。';
    return writing ? '已停止并模拟封存至 ${m.at(m.lastWrite)}。' : '已停止，尚无可确认的片段。';
  }

  // 仅在持机人确认后调用。校验失败时保留原角色和运行中的任务。
  String changeDevice(Device target, {required bool unbind}) {
    _guard();
    if (target != device) throw Rejected('设备关系已变化，请重新核对。');
    final result = target.monitor.running ? stopHere() : '';
    target.monitor.respondToPermission(false);
    if (unbind) {
      _devices.remove(_owner);
      target.monitor.dispose();
      _event(_owner, '解除配对');
      return '$result已解除本机配对。';
    }
    target.role = target.role.other;
    _event(_owner, '切换为${target.role.label}');
    return '$result已切换为${target.role.label}。';
  }
}
