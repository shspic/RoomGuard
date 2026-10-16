import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'api.dart';
import 'diagnostics.dart';
import 'models.dart';

void main() => runApp(const RoomGuardApp());

class RoomGuardApp extends StatelessWidget {
  const RoomGuardApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'RoomGuard', debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff244d42)),
      scaffoldBackgroundColor: const Color(0xfff4f7f5), useMaterial3: true),
    home: const GuardHome(),
  );
}

class GuardHome extends StatefulWidget {
  const GuardHome({super.key});
  @override
  State<GuardHome> createState() => _GuardHomeState();
}

class _GuardHomeState extends State<GuardHome> {
  final _address = TextEditingController(text: const String.fromEnvironment('API_URL'));
  final _username = TextEditingController();
  final _password = TextEditingController();
  GuardApi? _api;
  List<GuardDevice> _devices = [];
  List<Map<String, dynamic>> _events = [];
  Map<String, dynamic> _diagnostics = {};
  Map<String, dynamic>? _pairing, _command;
  Timer? _timer;
  bool _busy = false, _refreshing = false, _stale = true;
  int _tab = 0;
  String _error = '';

  @override
  void initState() {
    super.initState();
    DeviceDiagnostics.read().then((value) { if (mounted) setState(() => _diagnostics = value); });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _api?.close();
    _address.dispose(); _username.dispose(); _password.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() { _busy = true; _error = ''; });
    try { await action(); }
    catch (error) { if (mounted) setState(() => _error = error.toString()); }
    finally { if (mounted) setState(() => _busy = false); }
  }

  Future<void> _login() => _run(() async {
    final api = GuardApi(_address.text, allowLocalHttp:
      kDebugMode && const bool.fromEnvironment('ALLOW_LOCAL_HTTP'));
    try { await api.login(_username.text.trim(), _password.text); }
    catch (_) { api.close(); rethrow; }
    finally { _password.clear(); }
    if (!mounted) { api.close(); return; }
    setState(() => _api = api);
    await _refresh();
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
  });

  Future<void> _refresh() async {
    final api = _api;
    if (api == null || _refreshing) return;
    _refreshing = true;
    try {
      final results = await Future.wait([api.request('GET', '/v1/devices'), api.request('GET', '/v1/events')]);
      Map<String, dynamic>? updated;
      final command = _command;
      if (command != null && !['SUCCEEDED', 'FAILED', 'TIMED_OUT'].contains(command['status'])) {
        updated = await api.request('GET', '/v1/commands/${command['command_id']}');
      }
      if (!mounted || !identical(api, _api)) return;
      setState(() {
        _devices = (results[0]['devices'] as List).map((e) => GuardDevice.fromJson(e as Map<String, dynamic>)).toList();
        _events = (results[1]['events'] as List).cast<Map<String, dynamic>>();
        if (updated != null) _command = updated;
        _stale = false;
      });
    } catch (error) {
      if (mounted && identical(api, _api)) setState(() { _stale = true; _error = error.toString(); });
      if (!api.authenticated && mounted && identical(api, _api)) _clearSession();
    } finally { _refreshing = false; }
  }

  void _clearSession() {
    _timer?.cancel(); _api?.close();
    setState(() { _api = null; _devices = []; _events = []; _pairing = null; _command = null; _stale = true; });
  }

  Future<void> _issue(GuardDevice device, String action, {String? confirmation}) async {
    final api = _api;
    if (api == null) return;
    final result = await api.request('POST', '/v1/devices/${device.id}/commands', {
      'action': action, 'idempotency_key': newId(),
      if (action != 'QUERY_STATUS') 'capture_session_id': device.captureSession,
      'confirmation': ?confirmation,
      if (confirmation != null) 'confirmed': true,
    });
    if (mounted && identical(api, _api)) setState(() => _command = result);
    await _refresh();
  }

  Future<void> _danger(GuardDevice device, String action) async {
    final input = TextEditingController();
    final accepted = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text(action == 'STOP_MONITORING' ? '停止监测？' : '解除配对？'),
      content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text('目标：${device.name}'), const SizedBox(height: 12),
        Text(action == 'STOP_MONITORING' ? '这会请求设备结束采集和存档，实际停止仍需设备回传确认。'
          : '这会撤销业务访问。手机本地采集状态仍需端上确认。'),
        const SizedBox(height: 16),
        TextField(controller: input, obscureText: true, autocorrect: false, enableSuggestions: false,
          decoration: const InputDecoration(labelText: '账户密码', border: OutlineInputBorder())),
      ])),
      actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('验证并确认'))],
    ));
    final password = input.text;
    input.clear();
    // 弹窗退出动画结束后再释放输入控制器。
    Future<void>.delayed(const Duration(seconds: 1), input.dispose);
    if (accepted != true || !mounted) return;
    await _run(() async {
      final api = _api;
      if (api == null) return;
      final result = await api.request('POST', '/v1/auth/confirmations', {
        'action': action, 'device_id': device.id, 'password': password,
      });
      if (action == 'STOP_MONITORING') {
        await _issue(device, action, confirmation: result['confirmation'] as String);
      } else {
        await api.request('POST', '/v1/devices/${device.id}/unbind', {
          'confirmation': result['confirmation'], 'confirmed': true,
        });
        await _refresh();
      }
    });
  }

  Widget _deviceCard(GuardDevice device) => Card(child: Padding(padding: const EdgeInsets.all(20),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(device.name, style: Theme.of(context).textTheme.titleLarge),
      Text(device.platform == 'android' ? '安卓监测设备' : '苹果监测设备'),
      const SizedBox(height: 12), Chip(label: Text(device.label(stale: _stale))),
      Text('最近设备报告：${showTime(device.receivedAt)}'),
      Text('存档：${_stale || !device.actualIsCurrent ? '未确认' : {'WRITING': '设备报告写入中', 'READY': '就绪', 'ERROR': '异常'}[device.report?['storage']] ?? '未确认'}'),
      const Text('实时收听尚未启用'),
      const SizedBox(height: 16), Wrap(spacing: 8, runSpacing: 8, children: [
        OutlinedButton(onPressed: _busy ? null : () => _run(() => _issue(device, 'QUERY_STATUS')), child: const Text('查询状态')),
        OutlinedButton(onPressed: _busy || _stale || !device.canRequestRecovery ? null :
          () => _run(() => _issue(device, 'RECOVER_CAPTURE')), child: const Text('请求恢复')),
        TextButton(onPressed: _busy || _stale || device.captureSession == null ? null :
          () => _danger(device, 'STOP_MONITORING'), child: const Text('停止监测')),
        TextButton(onPressed: _busy ? null : () => _danger(device, 'UNBIND_DEVICE'), child: const Text('解除配对')),
      ]),
    ])));

  Widget _eventsView() => Column(children: [
    const Text('声音分类尚未接入。疑似声音事件不能作为入侵结论。'),
    if (_events.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('暂无事件')),
    for (final event in _events) Card(child: ListTile(
      title: Text(eventLabels[event['kind']] ?? '设备事件'), subtitle: Text(showTime(event['occurred_at'] as num?)),
      trailing: event['kind'] == 'DEVICE_UNREACHABLE' ? null : TextButton(
        onPressed: _busy ? null : () => _run(() async {
          await _api!.request('PATCH', '/v1/events/${event['event_id']}', {'false_positive': event['false_positive'] != true});
          await _refresh();
        }), child: Text(event['false_positive'] == true ? '撤销误报' : '标记误报')))),
  ]);

  Widget _pairingView() => Card(child: Padding(padding: const EdgeInsets.all(20), child: Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('配对设备', style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: 12), const Text('使用同一账户在监测手机上确认一次性材料。配对不会自动启动麦克风。'),
      const SizedBox(height: 16),
      FilledButton(onPressed: _busy ? null : () => _run(() async {
        final value = await _api!.request('POST', '/v1/pairings');
        if (mounted) setState(() => _pairing = value);
      }), child: const Text('生成配对材料')),
      if (_pairing != null) ...[const SizedBox(height: 16), SelectableText(_pairing!['code'] as String),
        Text('到期：${showTime(_pairing!['expires_at'] as num)}')],
      const SizedBox(height: 16), const Text('监测端采集尚未接入，当前版本仅提供业务主控。'),
    ])));

  Widget _diagnosticsView() => Card(child: Padding(padding: const EdgeInsets.all(20), child: Column(
    crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('本机诊断', style: Theme.of(context).textTheme.titleLarge),
      Text('系统：${_diagnostics['platform'] ?? '读取中'}'),
      Text('版本：${_diagnostics['os_version'] ?? '读取中'}'),
      Text('麦克风：${_diagnostics['microphone'] ?? '读取中'}'),
      const SizedBox(height: 12), const Text('诊断不会请求麦克风权限或启动采集。后台能力仍需本机实际验证。'),
    ])));

  Widget _loginView() => Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 460),
    child: Card(child: Padding(padding: const EdgeInsets.all(24), child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
        Text('连接您的房间', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 8), const Text('登录个人服务后查看已配对设备。'),
        const SizedBox(height: 24), TextField(controller: _address, keyboardType: TextInputType.url,
          autocorrect: false, decoration: const InputDecoration(labelText: 'HTTPS 服务地址', border: OutlineInputBorder())),
        const SizedBox(height: 12), TextField(controller: _username, autocorrect: false,
          decoration: const InputDecoration(labelText: '账户', border: OutlineInputBorder())),
        const SizedBox(height: 12), TextField(controller: _password, obscureText: true, autocorrect: false,
          enableSuggestions: false, decoration: const InputDecoration(labelText: '密码', border: OutlineInputBorder())),
        const SizedBox(height: 20), FilledButton(onPressed: _busy ? null : _login, child: const Text('登录主控端')),
        const SizedBox(height: 12), const Text('当前会话仅保存在内存，应用重新启动后需要登录。'),
      ])))));

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('RoomGuard'), actions: [if (_api != null) IconButton(
      tooltip: '退出登录', onPressed: _busy ? null : () => _run(() async {
        try { await _api?.logout(); } finally { if (mounted) _clearSession(); }
      }), icon: const Icon(Icons.logout))]),
    body: SafeArea(child: ListView(padding: const EdgeInsets.all(16), children: [
      if (_busy) const LinearProgressIndicator(),
      if (_error.isNotEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 12),
        child: Text(_error, style: TextStyle(color: Theme.of(context).colorScheme.error))),
      if (_api == null) _loginView()
      else if (_tab == 0) ...[
        Text('设备概览', style: Theme.of(context).textTheme.headlineMedium),
        const SizedBox(height: 8), const Text('失联时不能确认手机是否仍在本地采集。'),
        if (_stale) const Text('服务状态未确认，以下仅为最近信息。'),
        if (_command != null) Padding(padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(commandLabels[_command!['status']] ?? '命令状态未知')),
        if (_devices.isEmpty) const Padding(padding: EdgeInsets.all(32), child: Text('尚未配对设备')),
        for (final device in _devices) _deviceCard(device),
        TextButton(onPressed: _busy ? null : _refresh, child: const Text('刷新状态')),
      ] else if (_tab == 1) _eventsView()
      else if (_tab == 2) _pairingView()
      else _diagnosticsView(),
    ])),
    bottomNavigationBar: _api == null ? null : NavigationBar(selectedIndex: _tab,
      onDestinationSelected: (value) => setState(() => _tab = value), destinations: const [
        NavigationDestination(icon: Icon(Icons.devices), label: '设备'),
        NavigationDestination(icon: Icon(Icons.notifications_outlined), label: '事件'),
        NavigationDestination(icon: Icon(Icons.link), label: '配对'),
        NavigationDestination(icon: Icon(Icons.info_outline), label: '诊断'),
      ]),
  );
}
