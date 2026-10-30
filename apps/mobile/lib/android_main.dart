import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'api.dart';

void main() => runApp(const AndroidGuardApp());

class AndroidGuardApp extends StatelessWidget {
  const AndroidGuardApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'RoomGuard', debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: const Color(0xff244d42), useMaterial3: true),
    home: const AndroidHome(),
  );
}

class AndroidHome extends StatefulWidget {
  const AndroidHome({super.key});
  @override
  State<AndroidHome> createState() => _AndroidHomeState();
}

class _AndroidHomeState extends State<AndroidHome> {
  static const bridge = MethodChannel('roomguard/android');
  final address = TextEditingController(), username = TextEditingController();
  final password = TextEditingController(), name = TextEditingController(text: '我的安卓采集端');
  GuardApi? api;
  Timer? timer;
  Map<String, dynamic> snapshot = {};
  List<Map<String, dynamic>> devices = [];
  String role = 'LOCAL', selected = '', error = '';
  bool busy = false, refreshing = false, save = false, confirmed = false;
  int refreshCount = 0;
  bool get active => snapshot['mode'] != null && snapshot['mode'] != 'STOPPED';

  @override
  void initState() {
    super.initState();
    unawaited(refresh());
    timer = Timer.periodic(const Duration(seconds: 1), (_) => refresh());
  }
  @override
  void dispose() {
    timer?.cancel(); api?.close();
    address.dispose(); username.dispose(); password.dispose(); name.dispose();
    super.dispose();
  }
  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() { busy = true; error = ''; });
    try { await action(); }
    catch (issue) { if (mounted) setState(() => error = issue is PlatformException ? issue.message ?? '音频操作失败' : issue.toString()); }
    finally { if (mounted) setState(() => busy = false); }
  }
  Future<void> refresh() async {
    if (refreshing) return;
    refreshing = true;
    try {
      final value = await bridge.invokeMapMethod<String, dynamic>('status');
      if (!mounted || value == null) return;
      setState(() {
        snapshot = value;
        if (active) role = value['mode'] as String;
        if (address.text.isEmpty && value['server'] is String) address.text = value['server'] as String;
      });
      final current = api;
      if (current != null && ++refreshCount % 5 == 0) {
        final result = await current.request('GET', '/v1/devices');
        if (mounted && identical(api, current)) setState(() => devices = (result['devices'] as List).map((row) => Map<String, dynamic>.from(row as Map)).toList());
      }
    } catch (issue) { if (mounted) setState(() => error = '状态读取未确认：$issue'); }
    finally { refreshing = false; }
  }
  Future<void> stop() async {
    try { await bridge.invokeMethod<bool>('stop'); await refresh(); }
    catch (issue) { if (mounted) setState(() => error = '停止结果未确认：$issue'); }
  }
  Future<void> login() => run(() async {
    final next = GuardApi(address.text);
    try { await next.login(username.text.trim(), password.text); }
    catch (_) { next.close(); rethrow; }
    finally { password.clear(); }
    api?.close(); api = next;
    final result = await next.request('GET', '/v1/devices');
    if (mounted) setState(() => devices = (result['devices'] as List).map((row) => Map<String, dynamic>.from(row as Map)).toList());
  });
  Future<void> pairSource() => run(() async {
    final current = api;
    if (current == null || !confirmed) throw const ApiFailure('请先登录，并由本人确认配对');
    final material = await current.request('POST', '/v1/pairings');
    final result = await current.request('POST', '/v1/devices/pair', {
      'code': material['code'], 'name': name.text.trim(), 'platform': 'android', 'locally_confirmed': true,
    });
    await bridge.invokeMethod('configureSource', {
      'server': current.base.toString(), 'token': result['device_token'], 'device': result['device_id'],
    });
    await refresh();
  });
  Future<void> start() => run(() async {
    final args = <String, dynamic>{'mode': role};
    if (role == 'REMOTE') {
      final current = api;
      if (current == null || selected.isEmpty) throw const ApiFailure('请登录并选择音源');
      final matches = devices.where((row) => row['device_id'] == selected);
      if (matches.isEmpty) throw const ApiFailure('所选音源已不在当前设备列表');
      args.addAll({'server': current.base.toString(), 'token': current.accessToken,
        'device': selected, 'source': matches.first['name'], 'save': save});
    }
    await bridge.invokeMethod<bool>('start', args);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await refresh();
  });

  @override
  Widget build(BuildContext context) {
    final rows = (snapshot['segments'] as List? ?? []).whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
    final state = {'stopped': '已停止', 'starting': '正在等待实际音频', 'recording': '正在录音', 'listening': '正在收听', 'interrupted': '音频已中断'}[snapshot['state']] ?? '状态读取中';
    final seconds = (snapshot['seconds'] as num? ?? 0).toDouble();
    final age = (snapshot['frameAgeMs'] as num?)?.toInt();
    return Scaffold(appBar: AppBar(title: const Text('RoomGuard')), body: SafeArea(child: ListView(
      padding: const EdgeInsets.all(18), children: [
        Text(state, style: Theme.of(context).textTheme.headlineSmall),
        Text('${seconds.toStringAsFixed(1)} 秒实际音频 · 网络 ${snapshot['network'] ?? '未确认'}'),
        if (age != null && age > 5000) const Text('音频证据已过期，当前采集未确认'),
        if ((snapshot['lastError'] as String? ?? '').isNotEmpty) Text(snapshot['lastError'] as String, style: const TextStyle(color: Colors.red)),
        if (error.isNotEmpty) Text(error, style: const TextStyle(color: Colors.red)),
        const SizedBox(height: 12),
        FilledButton.icon(onPressed: stop, icon: const Icon(Icons.stop), label: const Text('停止录音 / 结束收听')),
        const SizedBox(height: 18),
        DropdownButtonFormField<String>(initialValue: role, key: ValueKey(role), decoration: const InputDecoration(labelText: '使用方式'),
          items: const [DropdownMenuItem(value: 'LOCAL', child: Text('仅录音（自己的麦克风）')),
            DropdownMenuItem(value: 'REMOTE', child: Text('收听端（选择已配对音源）')),
            DropdownMenuItem(value: 'SOURCE', child: Text('采集端（供已授权端收听）'))],
          onChanged: active || busy ? null : (value) => setState(() => role = value!)),
        const SizedBox(height: 12),
        Text('麦克风 ${snapshot['microphone'] == true ? '已授权' : '未授权'} · 通知 ${snapshot['notifications'] == true ? '已开启' : '未开启'}'),
        OutlinedButton(onPressed: busy || active ? null : () => run(() async {
          await bridge.invokeMethod('permissions', {'microphone': role != 'REMOTE'}); await refresh();
        }), child: Text(role == 'REMOTE' ? '申请运行通知权限' : '申请麦克风与运行通知权限')),
        if (role != 'LOCAL') ...[
          const Divider(height: 32),
          const Text('使用同一账户和私网 HTTPS 地址。配对和登录不会启动麦克风。'),
          TextField(controller: address, enabled: !active && !busy, decoration: const InputDecoration(labelText: 'HTTPS 服务地址')),
          TextField(controller: username, enabled: !active && !busy, decoration: const InputDecoration(labelText: '账户')),
          TextField(controller: password, enabled: !active && !busy, obscureText: true, autocorrect: false,
            enableSuggestions: false, decoration: const InputDecoration(labelText: '密码')),
          OutlinedButton(onPressed: active || busy ? null : login, child: Text(api == null ? '登录个人服务' : '重新登录')),
          if (role == 'SOURCE') ...[
            Text('本机 ${snapshot['paired'] == true ? '已保存设备配对' : '尚未配对'}'),
            TextField(controller: name, enabled: !active && !busy, decoration: const InputDecoration(labelText: '采集端名称')),
            CheckboxListTile(value: confirmed, onChanged: active || busy ? null : (value) => setState(() => confirmed = value == true),
              title: const Text('我在此设备确认配对，并知悉录音状态和停止入口')),
            OutlinedButton(onPressed: active || busy || !confirmed || api == null || snapshot['paired'] == true ? null : pairSource,
              child: const Text('将本机配对为采集端')),
            const Text('采集端没有选择其他音源的操作。断网时继续保存本机录音；恢复后仅重连仍在运行的采集会话。'),
          ] else ...[
            DropdownButtonFormField<String>(initialValue: devices.any((d) => d['device_id'] == selected) ? selected : null,
              key: ValueKey('$selected-${devices.length}'), decoration: const InputDecoration(labelText: '当前收听音源'),
              items: devices.map((d) => DropdownMenuItem(value: d['device_id'] as String,
                child: Text('${d['name']} · ${d['state']}'))).toList(),
              onChanged: active || busy ? null : (value) => setState(() => selected = value!)),
            CheckboxListTile(value: save, onChanged: active || busy ? null : (value) => setState(() => save = value == true),
              title: const Text('在线保存录音到本地')),
            const Text('仅保存当前收到的音源。切换前先停止并封存，不接入自己的麦克风。'),
          ],
        ],
        const SizedBox(height: 12),
        FilledButton(onPressed: active || busy ? null : start,
          child: Text(role == 'REMOTE' ? '连接并收听' : '本人主动开始录音')),
        if (busy) const LinearProgressIndicator(),
        const SizedBox(height: 24),
        const Text('每五分钟封存一个加密片段，每十二个完整片段为会话小时组。强停或重启不自动启麦。'),
        ExpansionTile(title: Text('本机录音库（最近 ${rows.length} 片）'), children: [
          for (final row in rows) ListTile(title: Text('${row['source']} · ${(row['seconds'] as num? ?? 0).toStringAsFixed(1)} 秒'),
            subtitle: Text('${DateTime.fromMillisecondsSinceEpoch((row['started'] as num).toInt()).toLocal()} · ${row['state']} · 组 ${row['group']}'),
            trailing: Wrap(children: [IconButton(tooltip: '播放', icon: const Icon(Icons.play_arrow),
              onPressed: active || busy || !['sealed','partial'].contains(row['state']) ? null : () => run(() async { await bridge.invokeMethod('play', {'id': row['id']}); })),
              IconButton(tooltip: '导出 WAV', icon: const Icon(Icons.save_alt),
                onPressed: busy || !['sealed','partial'].contains(row['state']) ? null : () => run(() async { await bridge.invokeMethod('export', {'id': row['id']}); }))])),
        ]),
      ],
    )));
  }
}
