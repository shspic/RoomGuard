import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import '../shared_inputs.dart' show ask;
import '../review.dart' show sendForTranscript;
import 'client.dart';
import 'retention.dart';
import 'sign_in.dart';

String stamp(dynamic at) {
  if (at == null) return '暂无记录';
  final date = at is int
      ? DateTime.fromMillisecondsSinceEpoch(at)
      : DateTime.parse(at as String).toLocal();
  return date.toString().substring(0, 19);
}

String connection(String key) =>
    const {'online': '在线', 'lost': '失联'}[key] ?? '未知';
String issue(String? key) =>
    const {
      'permission_required': '需要权限',
      'capture_interrupted': '采集中断',
      'write_failed': '写入失败',
      'storage_full': '空间不足',
      'transfer_interrupted': '传输中断',
      'alert_failed': '告警异常',
      'new_device_login': '新设备登录',
      'login_failed': '登录失败',
      'login_succeeded': '登录成功',
      'registered': '注册成功',
      'password_changed': '已改密',
      'password_reset': '已重置密码',
      'change_denied': '改密失败',
      'logged_out_all': '已退出全部会话',
      'device_paired': '已配对',
      'device_unbound': '已解绑',
      'device_role_changed': '切换角色',
      'account_enabled': '账号启用',
      'account_disabled': '账号停用',
      'capturing': '采集中',
      'writing': '写入中',
      'stopped': '已停止',
      'failed': '写入失败',
      'interrupted': '已中断',
      'unknown': '待核对',
      'off': '关闭',
      'on': '启用',
      'sending': '传送中',
      'local_only': '仅本地',
      'reconnected': '已重连',
      'lost': '失联',
    }[key] ??
    key ??
    '无';

class MonitorPanel extends StatelessWidget {
  const MonitorPanel(this.status, {super.key});
  final Json status;
  @override
  Widget build(BuildContext context) {
    final running = status['active'] == true;
    final ok =
        status['writing'] == 'writing' && status['capture'] == 'capturing';
    final reliable = status['reliable'] as int?;
    final age = reliable == null
        ? null
        : DateTime.now().millisecondsSinceEpoch - reliable;
    final warning =
        ['failed', 'storage_full'].contains(status['writing']) ||
        ['permission_required', 'interrupted'].contains(status['capture']);
    final title = warning
        ? '请检查采集或存储'
        : status['stopping'] == true
        ? '正在封存'
        : ok
        ? status['kind'] == 'local'
              ? '仅录音中'
              : '全天监测中'
        : running
        ? '等待采集和写入'
        : '本机未监测';
    return Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SizedBox.square(
                dimension: 54,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox.expand(
                      child: CircularProgressIndicator(
                        value: ok ? 1 : 0,
                        color: context.green,
                        backgroundColor: context.line,
                      ),
                    ),
                    Icon(
                      running ? Icons.mic_none_rounded : Icons.mic_off_outlined,
                      color: warning ? context.amber : context.green,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: type(
                        17,
                        warning ? context.amber : context.ink,
                        FontWeight.w700,
                      ),
                    ),
                    Text(
                      age == null || age < 0
                          ? '本次暂无可靠时间'
                          : '${age ~/ 1000} 秒前可靠写入',
                      style: type(14, context.sub),
                    ),
                  ],
                ),
              ),
            ],
          ),
          for (final (label, key, at) in [
            ('麦克风输入', 'capture', 'input'),
            ('本机存档', 'writing', 'reliable'),
          ]) ...[
            const SizedBox(height: 12),
            Divider(color: context.line),
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: type(15, context.ink, FontWeight.w600),
                  ),
                ),
                Text(
                  issue(status[key] ?? 'unknown'),
                  style: type(14, ok ? context.green : context.sub),
                ),
              ],
            ),
            Text(stamp(status[at]), style: type(13, context.sub)),
          ],
          const SizedBox(height: 14),
          Text(
            warning
                ? '请停止并检查权限、麦克风占用和剩余空间。已写入的片段可在本机录音中核对。'
                : '只保存到这部手机。确认采集和写入均正常后再锁屏。',
            style: type(13, warning ? context.amber : context.sub),
          ),
          if (status['unknownSince'] != null)
            Text(
              '上次任务意外中断，${stamp(status["unknownSince"])} 后的覆盖未知。请在本机核对录音并重新启动。',
              style: type(13, context.amber),
            ),
          if (status['silent'] == true && running)
            Text('有输入帧，当前样本为静音。', style: type(13, context.sub)),
          if (status['alertFailed'] == true)
            Text('声音检测曾中断，请检查本机空间。', style: type(13, context.amber)),
          if (!running && status['locked'] != true)
            TextButton(
              onPressed: () => bridge.invokeMethod<void>('settings'),
              child: const Text('打开本机权限设置'),
            ),
        ],
      ),
    );
  }
}

class Archive extends StatefulWidget {
  const Archive(
    this.scope,
    this.client,
    this.device,
    this.active,
    this.stop, {
    this.kind = 'monitor',
    this.source,
    this.protected = false,
    super.key,
  });
  final bool active;
  final Future<void> Function() stop;
  final Json scope;
  final RoomClient client;
  final Json device;
  final String kind;
  final Json? source;
  final bool protected;
  @override
  State<Archive> createState() => _ArchiveState();
}

class _ArchiveState extends State<Archive> {
  late bool active = widget.active;
  DateTime from = DateTime.now().subtract(const Duration(days: 1));
  DateTime until = DateTime.now().add(const Duration(minutes: 1));
  List clips = [];
  Retention? suggestions;
  List<String> gaps = [];
  String? playing;
  String message = '';
  bool busy = false, checking = false;
  late final Timer timer;
  int tick = 0;
  Json get args => {
    ...widget.scope,
    'kind': widget.kind,
    if (widget.source != null) 'source': widget.source!['device_id'],
    'from': suggestions == null ? from.millisecondsSinceEpoch : 0,
    'until': suggestions == null
        ? until.millisecondsSinceEpoch
        : DateTime.now().millisecondsSinceEpoch,
  };
  String get title => switch (widget.kind) {
    'local' => '主控本机录音',
    'copy' => '实收副本',
    _ => '本机录音',
  };
  String get origin => widget.source?['name'] ?? widget.device['name'];
  @override
  void initState() {
    super.initState();
    unawaited(load());
    timer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (checking || busy) return;
      checking = true;
      try {
        if (++tick % 10 == 0) await check();
        final state = await bridge.invokeMapMethod<String, dynamic>(
          'status',
          widget.scope,
        );
        if (mounted) {
          setState(() {
            active = state?['active'] == true;
            playing = state?['playing'];
            if (state?['playbackError'] == true) {
              message = '播放器无法解码此片段，不能确认可听覆盖。';
            }
          });
        }
      } catch (_) {
        await block();
      } finally {
        checking = false;
      }
    });
  }

  @override
  void dispose() {
    timer.cancel();
    unawaited(bridge.invokeMethod<void>('stopPlayback'));
    super.dispose();
  }

  Future<void> check() async {
    final binding = await widget.client.verify(widget.device);
    if (binding['device_id'] != widget.device['device_id'] ||
        binding['role'] != widget.device['role'] ||
        binding['role_version'] != widget.device['role_version']) {
      throw ApiError('role_changed', '角色已改变。');
    }
    if (widget.source != null) {
      await widget.client.mediaRequest(
        'devices/${widget.source!["device_id"]}/status',
      );
    }
  }

  Future<void> block() async {
    await bridge.invokeMethod<void>('stopPlayback');
    if (mounted) {
      setState(() {
        message = '无法核对账号或配对，已停止播放。请返回设备页刷新。';
        clips = [];
        gaps = [];
        playing = null;
      });
    }
  }

  Future<void> load() async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
    });
    try {
      gaps = [];
      if (suggestions == null && !from.isBefore(until)) {
        message = '开始时间应早于结束时间。';
        clips = [];
        return;
      }
      await check();
      if (!mounted) return;
      final rows = await bridge.invokeListMethod('clips', args) ?? [];
      clips = suggestions?.candidates(rows, DateTime.now()) ?? rows;
      if (suggestions == null) gaps = archiveGaps(clips, from, until);
    } on PlatformException catch (e) {
      message = e.message ?? '本机索引读取失败。';
      clips = [];
    } catch (_) {
      await block();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> retention() async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
    });
    try {
      await check();
      if (!mounted) return;
      final saved = await bridge.invokeMapMethod<String, dynamic>(
        'retention',
        args,
      );
      if (!mounted || saved == null) return;
      final last = Retention(saved['days'], saved['mib']);
      final selected = await pickRetention(context, '$origin · $title', last);
      if (!mounted || selected == null) return;
      if (last.days != selected.days || last.mib != selected.mib) {
        if (widget.protected &&
            await bridge.invokeMethod<bool>('authenticate', {
                  ...widget.scope,
                  'reason': '更改留存建议',
                }) !=
                true) {
          message = '身份验证未完成，未更改。';
          return;
        }
        await check();
        if (!mounted) return;
        await bridge.invokeMethod<void>('setRetention', {
          ...args,
          'days': selected.days,
          'mib': selected.mib,
        });
      }
      await bridge.invokeMethod<void>('stopPlayback');
      playing = null;
      suggestions = selected.unlimited ? null : selected;
    } on PlatformException catch (e) {
      message = e.message ?? '无法读取或保存留存建议。';
      return;
    } catch (_) {
      await block();
      return;
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (mounted) await load();
  }

  Future<void> play(String id) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
    });
    try {
      if (playing == id) {
        await bridge.invokeMethod<void>('stopPlayback');
        playing = null;
        return;
      }
      await check();
      if (!mounted) return;
      await bridge.invokeMethod<void>('play', {
        ...args,
        if (id != 'range') 'id': id,
      });
    } on PlatformException catch (e) {
      message = e.message ?? '回放失败。';
    } catch (_) {
      await block();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> action(String name, [Map? row]) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
    });
    bool refresh = false;
    try {
      await bridge.invokeMethod<void>('stopPlayback');
      playing = null;
      if (!mounted) return;
      if (name == 'delete') {
        if (!await ask(
          context,
          '删除本机片段？',
          '$origin · ${stamp(row!["start"])}\n验证后将删除此片段，无法恢复。已导出的文件不受影响。',
          '继续验证',
        )) {
          return;
        }
        if (!mounted ||
            await bridge.invokeMethod<bool>('authenticate', {
                  ...args,
                  'id': row['id'],
                  'reason': '删除录音',
                }) !=
                true) {
          message = '身份验证未完成，未删除。';
          return;
        }
      } else if (name == 'export') {
        if (!await ask(
          context,
          '导出实际留存声音？',
          '$origin → 本机选择的位置\n文件为未加密 WAV，缺口不补静音。请仅选择可信位置，iOS 选择目标文件夹。',
          '选择位置',
        )) {
          return;
        }
        if (!mounted ||
            await bridge.invokeMethod<bool>('pickExport', args) != true) {
          return;
        }
      }
      await check();
      if (!mounted) return;
      if (name == 'transcribe') {
        await sendForTranscript(
          context,
          widget.client,
          widget.device,
          widget.scope,
          Json.from(row!),
        );
      } else {
        await bridge.invokeMethod<void>(name, {
          ...args,
          if (row != null) 'id': row['id'],
        });
        if (name == 'delete') {
          refresh = true;
        } else {
          message = 'WAV 已导出到所选位置。';
        }
      }
    } on PlatformException catch (e) {
      message = e.message ?? '本机操作中断，请核对存储与权限。';
    } on ApiError catch (e) {
      message = e.message;
      if (e.expired || e.code == 'device_not_found') await block();
    } catch (_) {
      message = '操作结果待核对。请检查配对和目标位置。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (mounted && refresh) await load();
  }

  Future<void> pick(bool start) async {
    final before = start ? from : until;
    final date = await showDatePicker(
      context: context,
      initialDate: before,
      firstDate: DateTime(2000),
      lastDate: DateTime.now().add(const Duration(days: 1)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(before),
    );
    if (time == null || !mounted) return;
    final selected = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (start) {
      from = selected;
    } else {
      until = selected;
    }
    await bridge.invokeMethod<void>('stopPlayback');
    playing = null;
    if (!mounted) return;
    await load();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    bottomNavigationBar: active
        ? SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: ActionButton(
                widget.kind == 'monitor' ? '停止本机监测' : '停止本机录音',
                Icons.stop_rounded,
                () async {
                  await widget.stop();
                  if (mounted) await load();
                },
                stop: true,
              ),
            ),
          )
        : null,
    appBar: AppBar(
      title: Text(title),
      actions: [
        IconButton(
          tooltip: '刷新',
          onPressed: busy ? null : load,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: SafeArea(
      child: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Column(
                children: [
                  Text(
                    '$origin · ${widget.kind == "copy" ? "本机收到的远端声音" : "本机麦克风"} · ${widget.client.platform == "ios" ? "μ 律" : "AAC"}\n加密存于本机应用私有目录',
                    style: type(15, context.ink),
                  ),
                  if (active)
                    Text('请先停止本机录音再回放，避免录入播放声。', style: type(13, context.sub)),
                  if (suggestions == null) ...[
                    TextButton(
                      onPressed: busy ? null : () => pick(true),
                      child: Text('开始  ${stamp(from.millisecondsSinceEpoch)}'),
                    ),
                    TextButton(
                      onPressed: busy ? null : () => pick(false),
                      child: Text('结束  ${stamp(until.millisecondsSinceEpoch)}'),
                    ),
                    if (gaps.isNotEmpty)
                      Text(
                        '无可用索引的区间 ${gaps.length} 处，原因待核对。',
                        style: type(13, context.amber),
                      ),
                    if (clips.isNotEmpty)
                      Wrap(
                        children: [
                          if (!active)
                            TextButton(
                              onPressed: busy ? null : () => play('range'),
                              child: Text(playing == 'range' ? '停止播放' : '连续回放'),
                            ),
                          TextButton(
                            onPressed: busy ? null : () => action('export'),
                            child: const Text('导出区间'),
                          ),
                          TextButton(
                            onPressed: () => showDialog<void>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                scrollable: true,
                                title: const Text('按所选时段核对'),
                                content: Text(
                                  [
                                    '依据封存索引，能否播放以实际解码为准。',
                                    if (gaps.isEmpty)
                                      '未发现索引空白。'
                                    else
                                      '以下时段没有可用索引。',
                                    ...gaps,
                                  ].join('\n'),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx),
                                    child: const Text('返回'),
                                  ),
                                ],
                              ),
                            ),
                            child: const Text('查看缺口'),
                          ),
                        ],
                      ),
                  ] else ...[
                    Text(
                      '建议核对 · ${suggestions!.label}\n共 ${clips.length} 段，未自动删除。',
                    ),
                    TextButton(
                      onPressed: busy
                          ? null
                          : () async {
                              await bridge.invokeMethod<void>('stopPlayback');
                              if (!mounted) return;
                              playing = null;
                              suggestions = null;
                              await load();
                            },
                      child: const Text('返回所选时段'),
                    ),
                  ],
                  TextButton(
                    onPressed: busy ? null : retention,
                    child: const Text('留存建议'),
                  ),
                  if (busy) const LinearProgressIndicator(),
                  if (message.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.all(10),
                      child: Text(message, style: type(14, context.amber)),
                    ),
                  if (!busy &&
                      message.isEmpty &&
                      clips.isEmpty &&
                      suggestions == null)
                    const Text('所选时段暂无本机片段。'),
                ],
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.all(14),
            sliver: SliverList.builder(
              itemCount: clips.length,
              itemBuilder: (context, index) {
                final row = clips[index] as Map;
                final label = const {
                  'complete': '完整段',
                  'tail': '尾段',
                  'writing': '写入中',
                  'recovered': '已恢复部分',
                  'interrupted': '中断段',
                  'damaged': '损坏或无有效数据',
                }[row['state']];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Surface(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '${row["session"].toString().split("-").first} · 第 ${row["group"]} 组 · 第 ${row["part"]} 段',
                          style: type(15, context.ink, FontWeight.w600),
                        ),
                        Text(
                          '${stamp(row["start"])} 至\n${stamp(row["end"])}',
                          style: type(14, context.sub),
                        ),
                        Text(
                          '$label · ${(row["samples"] / 16000).toStringAsFixed(3)} 秒 · ${row["bytes"]} 字节',
                          style: type(14, context.sub),
                        ),
                        if (!active &&
                            !['damaged', 'writing'].contains(row['state']))
                          TextButton(
                            onPressed: busy ? null : () => play(row['id']),
                            child: Text(playing == row['id'] ? '停止播放' : '回放本段'),
                          ),
                        Wrap(
                          children: [
                            if (widget.kind == 'monitor' &&
                                !widget.client.publicEntry &&
                                [
                                  'complete',
                                  'tail',
                                  'interrupted',
                                  'recovered',
                                ].contains(row['state']))
                              TextButton(
                                onPressed: busy
                                    ? null
                                    : () => action('transcribe', row),
                                child: const Text('本机转写'),
                              ),
                            if (row['state'] != 'writing')
                              TextButton(
                                onPressed: busy
                                    ? null
                                    : () => action('delete', row),
                                child: Text(
                                  '验证删除',
                                  style: type(14, context.danger),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

List<String> archiveGaps(List clips, DateTime from, DateTime until) {
  final gaps = <String>[];
  final rows =
      clips
          .where(
            (e) => [
              'complete',
              'tail',
              'interrupted',
              'recovered',
            ].contains(e['state']),
          )
          .toList()
        ..sort((a, b) => (a['start'] as int).compareTo(b['start'] as int));
  var next = from.millisecondsSinceEpoch;
  final end = until.millisecondsSinceEpoch;
  String display(int at) => DateTime.fromMillisecondsSinceEpoch(at).toString();
  for (final row in rows) {
    final start = (row['start'] as int).clamp(next, end);
    if (start > next) gaps.add('${display(next)} 至 ${display(start)}');
    next = (row['end'] as int).clamp(start, end);
  }
  if (next < end) gaps.add('${display(next)} 至 ${display(end)}');
  return gaps;
}
