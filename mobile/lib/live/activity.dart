import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../accounts/device.dart' show ask;
import '../accounts/forms.dart' show field;
import '../theme.dart';
import 'client.dart';
import 'health.dart';
import 'monitor_panel.dart';

const actionStates = {
  'sent': '已发送',
  'received': '已接收',
  'running': '执行中',
  'success': '成功',
  'failed': '失败',
  'timeout': '超时',
  'inactive': '会话失效',
  'expired': '已过期',
  'denied': '未获授权',
  'error': '执行异常',
  'unsupported': '设备不支持',
  'playing': '播放中',
  'waiting': '等待播放',
  'interrupted': '中断',
  'ended': '结束',
};

String eventTitle(String key) =>
    const {
      'loud': '突发高音量',
      'impact': '明显撞击',
      'glass': '疑似玻璃破碎',
      'noise': '持续异常噪声',
      'lost': '设备失联',
      'reconnected': '恢复连接',
    }[key] ??
    issue(key);

String summary(dynamic s) {
  if (s == null) return '暂无设备报告';
  return '采集 ${issue(s["capture"])}${s["silence"] == true ? " · 静音帧" : ""} · 存档 ${issue(s["writing"])}\n'
      '传输 ${issue(s["transmission"])} · 声音告警 ${issue(s["sound_alert"])}\n'
      '最后输入  ${stamp(s["input_at"])}\n最后可靠写入  ${stamp(s["last_reliable_write_at"])}';
}

/// 只显示本次同步中仍然配对的设备。旧账号或已切换角色的迟到响应直接丢弃。
class StationReminders {
  final latest = <String, Json>{};
  final unavailable = <String>{};
  int _generation = 0;
  bool _pending = false;

  void clear() {
    _generation++;
    latest.clear();
    unavailable.clear();
    _pending = false;
  }

  Future<void> refresh(RoomClient client, List<Json> devices) async {
    final ids = {
      for (final row in devices)
        if (row['role'] == 'monitor') row['device_id'] as String,
    };
    latest.removeWhere((id, _) => !ids.contains(id));
    unavailable.retainAll(ids);
    if (_pending) return;
    _pending = true;
    final generation = _generation;
    Future<void> sync(String id) async {
      try {
        final data = await client.mediaRequest('devices/$id/activity');
        if (_generation != generation) return;
        final events = (data['events'] as List).cast<Json>();
        final item = events
            .where((row) => row['false_alarm'] != true)
            .firstOrNull;
        if (item == null) {
          latest.remove(id);
        } else {
          latest[id] = item;
        }
        unavailable.remove(id);
      } catch (_) {
        if (_generation != generation) return;
        latest.remove(id);
        unavailable.add(id);
      }
    }

    try {
      final sources = ids.toList();
      for (int i = 0; i < sources.length && generation == _generation; i += 4) {
        await Future.wait(sources.skip(i).take(4).map(sync));
      }
    } finally {
      if (_generation == generation) _pending = false;
    }
  }
}

class ActivityLog extends StatefulWidget {
  const ActivityLog(
    this.api,
    this.device, {
    required this.controller,
    required this.binding,
    this.stop,
    super.key,
  });
  final RoomClient api;
  final Json device, binding;
  final bool controller;
  final Future<void> Function()? stop;
  @override
  State<ActivityLog> createState() => _ActivityLogState();
}

class _ActivityLogState extends State<ActivityLog> {
  late final String path = 'devices/${widget.device["device_id"]}';
  late final Timer timer;
  Json? status, data;
  bool busy = false;
  String notice = '';
  @override
  void initState() {
    super.initState();
    unawaited(load());
    timer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(load()),
    );
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  Future<void> load({Future<void> Function()? action}) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      final bound = await widget.api.verify(widget.binding);
      if (bound['device_id'] != widget.binding['device_id'] ||
          bound['role'] != widget.binding['role'] ||
          bound['role_version'] != widget.binding['role_version']) {
        throw ApiError('role_changed', '本机角色或配对已变化，请返回设备管理。');
      }
      if (!mounted) return;
      if (action != null) await action();
      if (!mounted) return;
      final fresh = await widget.api.mediaRequest('$path/status');
      final detail = await widget.api.mediaRequest('$path/activity');
      if (mounted) {
        status = fresh;
        data = detail;
        notice = '';
      }
    } catch (e) {
      status = null;
      data = null;
      notice = e is ApiError ? e.message : '状态未知，请重新核对。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> command(String kind) async {
    if (busy) return;
    final stop = kind == 'stop';
    if (!await ask(
          context,
          '${commandNames[kind]}？',
          '${widget.device["name"]}\n${stop ? "停止会结束备用机输入并封存录音。再次启动必须在原机操作。" : "等待原机执行回执。已停止的麦克风不会开启。"}',
          stop ? '继续验证' : '发送请求',
        ) ||
        !mounted) {
      return;
    }
    String? password;
    if (stop) {
      final secret = TextEditingController();
      try {
        password = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('验证后停止监测'),
            content: field('当前密码', secret, secret: true),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, secret.text),
                child: const Text('验证并停止'),
              ),
            ],
          ),
        );
      } finally {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          secret.dispose();
        });
      }
      if (!mounted || password == null || password.isEmpty) return;
    }
    await load(
      action: () async {
        await widget.api.update('$path/commands', {
          'kind': kind,
          'controller_key': widget.binding['device_key'],
          'confirm': true,
          if (stop) 'current_password': password,
        });
        password = null;
      },
    );
  }

  Widget section(
    String title,
    List<dynamic> rows,
    Widget Function(dynamic) body,
  ) => ExpansionTile(
    title: Text('$title · ${rows.length}'),
    initiallyExpanded: title == '执行回执' || title == '异常与声音事件',
    children: rows.isEmpty
        ? [const ListTile(title: Text('暂无记录'))]
        : [
            for (final row in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Surface(child: body(row)),
              ),
          ],
  );

  @override
  Widget build(BuildContext context) {
    final report = status?['last_snapshot'];
    final online = status?['connection'] == 'online';
    final current = status?['current'];
    return Scaffold(
      bottomNavigationBar: widget.stop == null
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: ActionButton(
                  widget.controller ? '停止本机录音' : '停止本机监测',
                  Icons.stop_rounded,
                  () async {
                    await widget.stop!();
                    if (context.mounted) Navigator.pop(context);
                  },
                  stop: true,
                ),
              ),
            ),
      appBar: AppBar(
        title: const Text('运行报告'),
        actions: [
          IconButton(
            onPressed: busy ? null : load,
            tooltip: '刷新报告',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              widget.device['name'],
              style: type(21, context.ink, FontWeight.w700),
            ),
            if (busy) const LinearProgressIndicator(),
            if (notice.isNotEmpty) Text(notice, style: type(14, context.amber)),
            if (status != null)
              Surface(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${connection(status!["connection"])} · 最后报告 ${stamp(status!["last_report_at"])}',
                    ),
                    if (!online)
                      Text(
                        '当前采集与存档未知。请在原机检查供电、网络和权限。',
                        style: type(14, context.amber),
                      ),
                    if (online && current?['locked'] == true)
                      const Text('原机已报告管理页锁定'),
                    Text(
                      '上次报告\n${summary(report)}',
                      style: type(14, context.sub),
                    ),
                  ],
                ),
              ),
            if (widget.controller && status != null) ...[
              const SizedBox(height: 12),
              Text('控制请求', style: type(17, context.ink, FontWeight.w600)),
              const Text('仅可在已授权的监测会话内操作。失联期间只可延后查询状态。'),
              Wrap(
                spacing: 8,
                children: [
                  for (final item in commandNames.entries)
                    TextButton(
                      onPressed: busy || (!online && item.key != 'query')
                          ? null
                          : () => command(item.key),
                      child: Text(
                        item.value,
                        style: item.key == 'stop'
                            ? TextStyle(color: context.danger)
                            : null,
                      ),
                    ),
                ],
              ),
            ],
            if (data != null) ...[
              section(
                '执行回执',
                data!['commands'],
                (row) => Text(
                  '${commandNames[row["kind"]]} · ${actionStates[row["state"]]} ${actionStates[row["reason"]] ?? ""}\n'
                  '${row["id"]}\n发起 ${stamp(row["created_at"])}\n有效至 ${stamp(row["expires_at"])}'
                  '${[for (final receipt in row["receipts"] ?? []) "\n${stamp(receipt["at"])} ${actionStates[receipt["state"]]}${receipt["late"] == true ? " · 迟到" : ""}"].join()}',
                ),
              ),
              section(
                '异常与声音事件',
                data!['events'],
                (row) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${eventTitle(row["kind"])} · ${stamp(row["at"])}'),
                    if (row['confidence'] != null) ...[
                      Text(
                        '初筛置信度 ${(100 * row["confidence"]).round()}% · ${row["false_alarm"] == true ? "已标误报" : "待复核"}',
                      ),
                      if (row["false_alarm"] != true)
                        TextButton(
                          onPressed: busy
                              ? null
                              : () async {
                                  if (await ask(
                                        context,
                                        '标记误报？',
                                        '只更新这条声音事件的处理状态。',
                                        '标记',
                                      ) &&
                                      mounted) {
                                    await load(
                                      action: () => widget.api.update(
                                        '$path/events/${row["id"]}/false-alarm',
                                        {'confirm': true},
                                      ),
                                    );
                                  }
                                },
                          child: const Text('标记误报'),
                        ),
                    ],
                  ],
                ),
              ),
              section(
                '本端收听记录',
                data!['playback'],
                (row) => Text(
                  '${actionStates[row["state"]]} · ${stamp(row["at"])}\n最近收帧 ${stamp(row["received_at"])}\n播放器处理 ${stamp(row["processed_at"])}',
                ),
              ),
              section(
                '监测报告',
                data!['reports'],
                (row) => Text(
                  '${stamp(row["observed_at"])} · 第 ${row["sequence"]} 次报告\n${summary(row["snapshot"])}',
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
