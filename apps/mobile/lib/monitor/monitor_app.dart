import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'audio_bridge.dart';
import 'audio_controller.dart';

class RoomGuardMonitor extends StatelessWidget {
  const RoomGuardMonitor({super.key, this.bridge, this.poll = true});
  final AudioBridge? bridge;
  final bool poll;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'RoomGuard',
    theme: ThemeData(
      colorSchemeSeed: const Color(0xff245449),
      useMaterial3: true,
    ),
    home: MonitorPage(bridge: bridge ?? NativeAudioBridge(), poll: poll),
  );
}

class MonitorPage extends StatefulWidget {
  const MonitorPage({required this.bridge, required this.poll, super.key});
  final AudioBridge bridge;
  final bool poll;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage> with WidgetsBindingObserver {
  late final AudioController controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    controller = AudioController(widget.bridge);
    if (widget.poll) controller.beginPolling();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) controller.refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.dispose();
    super.dispose();
  }

  String duration(double seconds) {
    final total = seconds.floor();
    return '${(total ~/ 3600).toString().padLeft(2, '0')}:'
        '${(total ~/ 60 % 60).toString().padLeft(2, '0')}:'
        '${(total % 60).toString().padLeft(2, '0')}';
  }

  String date(Object? seconds) {
    if (seconds is! num) return '时间未知';
    final value = DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round())
        .toLocal();
    return '${value.month}/${value.day} ${value.hour.toString().padLeft(2, '0')}:'
        '${value.minute.toString().padLeft(2, '0')}:${value.second.toString().padLeft(2, '0')}';
  }

  String shortSession(String value) =>
      value.length > 8 ? value.substring(0, 8) : value;

  Future<void> copyDiagnostics() async {
    final value = {
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'observedAt': controller.observedAt?.toUtc().toIso8601String(),
      'transportError': controller.error,
      'snapshot': controller.snapshot?.data,
    };
    await Clipboard.setData(
      ClipboardData(text: const JsonEncoder.withIndent('  ').convert(value)),
    );
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已复制状态、文件索引和运行记录，不含录音内容')));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final snapshot = controller.snapshot;
      final active = snapshot?.active == true;
      final status = controller.recording
          ? '正在录音 · 已收到并写入音频'
          : !controller.recent
          ? '状态待确认'
          : switch (snapshot?.state) {
              'starting' => '正在启动 · 等待有效音频',
              'interrupted' => '已中断 · 请检查后手动恢复',
              'error' => '录音异常 · 请检查运行记录',
              'recording' => '音频帧已陈旧 · 状态待确认',
              'stopped' => '录音已停止',
              _ => '尚未开始录音',
            };
      final permission = switch (snapshot?.permission) {
        'granted' => '已授权',
        'denied' => '已拒绝，请在系统设置中修改',
        _ => '尚未授权',
      };
      final files = snapshot?.segments ?? const <Map<String, Object?>>[];
      final groups = <String, List<Map<String, Object?>>>{};
      for (final file in files) {
        final key =
            '${file['session']} / ${AudioSnapshot.number(file['group']).toInt() + 1}';
        groups.putIfAbsent(key, () => []).add(file);
      }
      return Scaffold(
        appBar: AppBar(title: const Text('RoomGuard · 本机录音')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              const Text(
                'iPhone 本地原型',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              const Text('录音仅保存在这部手机。请在确认环境适合录音后主动开始。系统麦克风指示由 iOS 显示。'),
              const SizedBox(height: 20),
              Semantics(
                liveRegion: true,
                child: Text(
                  status,
                  key: const Key('capture-status'),
                  style: const TextStyle(fontSize: 18),
                ),
              ),
              Text('本次实际写入时长：${duration(snapshot?.seconds ?? 0)}'),
              Text('麦克风权限：$permission'),
              if (snapshot?.data['lastFrame'] != null)
                Text('最近有效音频：${date(snapshot!.data['lastFrame'])}'),
              if (controller.error != null || snapshot?.error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    controller.error ?? snapshot!.error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  OutlinedButton(
                    onPressed:
                        controller.busy || snapshot?.permission == 'granted'
                        ? null
                        : () => controller.perform('requestPermission'),
                    child: const Text('申请麦克风权限'),
                  ),
                  FilledButton(
                    onPressed:
                        controller.busy ||
                            !controller.recent ||
                            active ||
                            snapshot?.playbackId != null ||
                            snapshot?.permission != 'granted'
                        ? null
                        : () => controller.perform('start'),
                    child: const Text('开始录音'),
                  ),
                  FilledButton.tonal(
                    onPressed: () => controller.perform('stop'),
                    child: const Text('停止录音'),
                  ),
                  if (snapshot?.playbackId != null)
                    OutlinedButton(
                      onPressed: controller.busy
                          ? null
                          : () => controller.perform('stopPlayback'),
                      child: const Text('停止播放'),
                    ),
                  TextButton(
                    onPressed: controller.busy ? null : controller.refresh,
                    child: const Text('刷新状态'),
                  ),
                  TextButton(
                    onPressed: snapshot == null ? null : copyDiagnostics,
                    child: const Text('复制诊断记录'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const Text('每 5 分钟封存一片；每连续 12 个完整片段属于同一小时组。中断后需要手动恢复，不会自动启麦。'),
              const Divider(height: 36),
              Text(
                '本地文件（最近 ${files.length} 条，最多显示 200 条）',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              if (files.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text('没有已索引的录音文件。'),
                ),
              for (final entry in groups.entries) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 18),
                  child: Text(
                    '会话 ${shortSession(entry.key.split(' / ').first)} · 组 ${entry.key.split(' / ').last}'
                    ' · 完整片 ${entry.value.where((f) => f['status'] == 'sealed').length}/12',
                  ),
                ),
                for (final file in entry.value)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      '${date(file['started'])} · ${duration(AudioSnapshot.number(file['seconds']))}',
                    ),
                    subtitle: Text(
                      '${fileStatus(file['status'])} · ${AudioSnapshot.number(file['bytes']).toInt()} 字节\n${file['name']}',
                    ),
                    trailing: IconButton(
                      tooltip: '播放录音',
                      icon: const Icon(Icons.play_arrow),
                      onPressed:
                          active ||
                              controller.busy ||
                              !{'sealed', 'partial'}.contains(file['status'])
                          ? null
                          : () => controller.perform(
                              'play',
                              file['id'] as String,
                            ),
                    ),
                  ),
              ],
              const Divider(height: 36),
              Text(
                '运行记录（最近 30 条）',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              for (final event
                  in snapshot?.events ?? const <Map<String, Object?>>[])
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${event['detail']}'),
                  subtitle: Text('${date(event['at'])} · ${event['code']}'),
                ),
              const SizedBox(height: 20),
              const Text('锁屏、来电、强制退出和重新签名后的实际行为，以这部 iPhone 的测试记录为准。'),
            ],
          ),
        ),
      );
    },
  );

  String fileStatus(Object? status) => switch (status) {
    'sealed' => '完整片段',
    'partial' => '不足五分钟',
    'writing' => '正在写入',
    'recovery_required' => '异常结束，待恢复检查',
    'failed' => '保存失败',
    _ => '状态未知',
  };
}
