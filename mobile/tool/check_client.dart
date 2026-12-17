// 仅用于与隔离的双端测试进程通过匿名管道交换合成数据。
import 'dart:convert';
import 'dart:io';

import 'package:roomguard_monitor/live/client.dart';

Future<void> main() async {
  late RoomClient api;
  late Json settings;
  Json? offer;
  Json? device;
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final input = jsonDecode(line) as Json;
    final action = input['action'];
    try {
      if (action == 'init') {
        settings = input;
        final trust = SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificatesBytes(utf8.encode(input['cert'] as String));
        api = RoomClient(input['url'], input['installation'], trust: trust);
      } else if (action == 'login') {
        await api.authenticate(
          'email',
          settings['address'],
          'password',
          password: input['password'],
        );
        if ((await api.me())['is_admin'] != false) throw StateError('角色异常');
      } else if (action == 'send') {
        await api.send('email', settings['address'], 'login');
      } else if (action == 'otp') {
        await api.authenticate(
          'email',
          settings['address'],
          'login',
          code: input['code'],
        );
      } else if (action == 'pair') {
        offer = await api.offer('测试房间', 'monitor');
        if ((await api.devices()).isNotEmpty) throw StateError('未确认的设备不可见');
      } else if (action == 'confirm') {
        final created = await api.confirm(offer!);
        device = {...created, ...await api.verify(created)};
      } else if (action == 'switch') {
        final updated = await api.switchRole(device!, input['role']);
        device = {...device, ...updated};
        if (updated['role'] != input['role']) throw StateError('角色变更失败');
      } else if (action == 'report') {
        await api.report(device!, 1, {
          'capture': 'stopped',
          'writing': 'stopped',
          'transmission': 'local_only',
          'sound_alert': 'off',
          'last_reliable_write_at': null,
        });
      } else if (action == 'verify') {
        await api.verify(device!);
      } else if (action == 'me') {
        await api.me();
      } else if (action == 'change') {
        await api.change(input['password'], input['new']);
      } else if (action == 'end') {
        api.close();
        break;
      } else {
        throw StateError('未知测试动作');
      }
      stdout.writeln('ok');
    } on ApiError catch (e) {
      stdout.writeln(e.code);
    } catch (_) {
      stdout.writeln('unexpected');
    }
  }
}
