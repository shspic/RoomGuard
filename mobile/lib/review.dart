import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:material_ui/material_ui.dart';

import 'shared_inputs.dart' show ask;
import 'live/client.dart';
import 'live/sign_in.dart' show bridge;

const _sealed = {'complete', 'tail', 'recovered', 'interrupted'};
String _stamp(int ms) => DateTime.fromMillisecondsSinceEpoch(ms).toString();
String _window(Json item) =>
    '${_stamp(item["start_ms"])} 至 ${_stamp(item["end_ms"])}';

Future<void> _check(
  BuildContext context,
  RoomClient client,
  Json device,
  Json scope, [
  int? expires,
]) async {
  final live = await client.verify(device);
  final status = await bridge.invokeMapMethod<String, dynamic>('status', scope);
  if (!context.mounted ||
      WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
      status?['locked'] != false ||
      scope['account'] == null ||
      client.account != scope['account'] ||
      client.origin != scope['origin'] ||
      device['device_id'] != scope['device'] ||
      live['device_id'] != device['device_id'] ||
      live['role'] != 'monitor' ||
      live['role_version'] != device['role_version'] ||
      expires != null && DateTime.now().millisecondsSinceEpoch >= expires) {
    throw ApiError('scope', '操作已暂停，请核对前台、管理锁、配对和授权期限。');
  }
}

Future<Uint8List> _read(Json scope, Json clip, int from, int until) async {
  if (!_sealed.contains(clip['state']) || until <= from) {
    throw ApiError('unsealed', '仅可选已封存且可读取的监测片段。');
  }
  final wav = await bridge.invokeMethod<Uint8List>('readRange', {
    ...scope,
    'kind': 'monitor',
    'id': clip['id'],
    'from': from,
    'until': until,
  });
  if (wav == null ||
      wav.length <= 44 ||
      wav.length > 9600044 ||
      wav.length - 44 > (until - from) * 32 ||
      wav.length.isOdd) {
    throw ApiError('format', '无法核对选中片段的长度，未发送。');
  }
  return wav;
}

Future<void> sendForTranscript(
  BuildContext context,
  RoomClient client,
  Json device,
  Json scope,
  Json clip,
) async {
  final profile = await client.me();
  if (client.publicEntry ||
      (profile['fleet'] == true && profile['public'] != false)) {
    throw ApiError('private_required', '录音转写仅允许经私网交给本人 Windows 后端。');
  }
  if (!context.mounted) return;
  final int start = clip['start'], end = clip['end'];
  if (!await ask(
    context,
    '单独授权 Windows 本机转写？',
    '${device["name"]} · ${_stamp(start)} 至 ${_stamp(end)}\n'
        '仅本段原音经私网发往本人 Windows 服务 ${client.origin}，用于本地转写和摘要。'
        '授权 30 分钟。结果留在后端，不授权发送给云模型。',
    '授权并提交',
  )) {
    return;
  }
  if (!context.mounted) return;
  await _check(context, client, device, scope);
  final wav = await _read(scope, clip, start, end + 1);
  if (!context.mounted) return;
  final job = await client.mediaRequest(
    'analysis/phone/${device["device_id"]}',
    {
      'device_key': device['device_key'],
      'granted': true,
      'clip_id': clip['id'],
      'start_ms': start,
      'samples': (wav.length - 44) ~/ 2,
      'sha256': sha256.convert(wav).toString(),
    },
  );
  if (!context.mounted) return;
  await _check(
    context,
    client,
    device,
    scope,
    DateTime.parse(job['expires_at']).millisecondsSinceEpoch,
  );
  await client.upload(
    'analysis/jobs/${job["id"]}/audio/${clip["id"]}',
    device['device_key'],
    wav,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已提交，请在主控「模型与分析」核对处理结果。')));
  }
}

Future<void> reviewRequests(
  BuildContext context,
  RoomClient client,
  Json device,
  Json scope,
  bool Function() current,
) async {
  final base = 'devices/${device["device_id"]}/reviews';
  final proof = {'device_key': device['device_key']};
  final inbox = await client.mediaRequest('$base/inbox', proof);
  final items = (inbox['items'] as List).cast<Json>();
  if (!context.mounted || !current()) return;
  if (items.isEmpty) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('没有待确认的取件申请。')));
    return;
  }
  final item = await showDialog<Json>(
    context: context,
    builder: (ctx) => SimpleDialog(
      title: const Text('选择本人已授权设备的申请'),
      children: [
        for (final it in items)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, it),
            child: Text(
              '${_window(it)}\n申请 ${it["id"].substring(0, 8)} · ${_stamp(it["expires_ms"])} 前有效',
            ),
          ),
      ],
    ),
  );
  if (item == null || !context.mounted || !current()) return;
  final int start = item['start_ms'],
      end = item['end_ms'],
      deadline = item['expires_ms'];
  await _check(context, client, device, scope, deadline);
  if (!context.mounted || !current()) return;
  final rows = await bridge.invokeListMethod('clips', {
    ...scope,
    'kind': 'monitor',
    'from': start,
    'until': end,
  });
  final sent = (item['clips'] as List).map((v) => v['id']).toSet();
  final todo = (rows ?? [])
      .map((v) => Json.from(v))
      .where(
        (v) =>
            _sealed.contains(v['state']) &&
            !sent.contains(v['id']) &&
            v['start'] < end &&
            v['end'] > start,
      )
      .toList();
  if (!context.mounted ||
      !current() ||
      !await ask(
        context,
        '允许本人已授权设备取回录音？',
        '${device["name"]} · ${_window(item)}\n'
            '请与本人申请设备核对申请号 ${item["id"].substring(0, 8)}。仅发送区间内已封存原音，新增 ${todo.length} 段，已暂存 ${sent.length} 段。'
            '经 ${client.origin} 的 HTTPS 入口和服务内存中转给 ${item["recipient"] ?? "本人浏览器"}，用于${item['purpose'] == 'export'
                ? '导出'
                : item['purpose'] == 'history'
                ? '回听'
                : '回听和导出'}，不授权分析。${_stamp(deadline)} 到期。',
        '批准本次',
      )) {
    return;
  }
  final route = '$base/${item["id"]}';
  for (final clip in todo) {
    if (!context.mounted || !current()) return;
    await _check(context, client, device, scope, deadline);
    if (!current()) return;
    final left = max(start, clip['start'] as int);
    final bytes = await _read(
      scope,
      clip,
      left,
      min(end, (clip['end'] as int) + 1),
    );
    if (!context.mounted || !current()) return;
    await _check(context, client, device, scope, deadline);
    if (!current()) return;
    await client.upload(
      '$route/parts/${clip["id"]}/$left',
      device['device_key'],
      bytes,
    );
  }
  if (!context.mounted || !current()) return;
  await _check(context, client, device, scope, deadline);
  if (!current()) return;
  await client.mediaRequest('$route/finish', proof);
  if (context.mounted && current()) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已确认 ${sent.length + todo.length} 段，请在原申请设备取回。')),
    );
  }
}
