part of '../live_main.dart';

String roleName(Object? role) => switch (role) {
  'controller' => '主控端',
  'monitor' => '录音端',
  'listener' => '监听端',
  _ => '待分配',
};
String diskSize(dynamic bytes) =>
    bytes is num ? '${(bytes / 1048576).toStringAsFixed(1)} MiB' : '未知';
String requestId() {
  final r = Random.secure();
  final b = List.generate(16, (_) => r.nextInt(256));
  b[6] = 64 | (b[6] & 15);
  b[8] = 128 | (b[8] & 63);
  final h = b.map((n) => n.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

String clipVersion(Json row) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          for (final k in [
            'id',
            'session',
            'start',
            'end',
            'samples',
            'bytes',
            'state',
          ])
            row[k],
        ]),
      ),
    )
    .toString();

extension _Fleet on _HomeState {
  List<Json> get nodes => (fleet!['nodes'] as List).cast<Json>();
  Json get own => nodes.singleWhere((r) => r['id'] == fleet!['self']);
  Json? access(Object? target, Object? source) =>
      (fleet?['grants'] as List? ?? [])
          .cast<Json>()
          .where(
            (g) =>
                g['listener'] == target &&
                g['source'] == source &&
                DateTime.parse(g['expires_at']).isAfter(DateTime.now()),
          )
          .firstOrNull;
  bool hasRight(Json row, String key) =>
      chief || access(fleet?['self'], row['device_id'])?[key] == true;

  Future<void> restoreArchive() async {
    final client = api!;
    if (active ||
        device != null ||
        !needsProof ||
        _HomeState.fixedHost.isEmpty ||
        serverOrigin(_HomeState.fixedHost) != client.origin) {
      return;
    }
    final address = await fields('核对原配对地址', [
      '旧 HTTPS 地址，仅用于本机查找',
    ], hidden: false);
    if (address == null || !mounted) return;
    final previous = serverOrigin(address.single);
    if (previous == client.origin) return;
    final oldScope = {...scope, 'origin': previous};
    final entry = await bridge.invokeMethod<String>('binding', oldScope);
    if (entry == null) throw ApiError('missing', '原地址下没有这个账号的配对证明。');
    final original = jsonDecode(entry) as Json;
    final archive = original['archive_origin'] ?? previous;
    if (!await confirm(
      '核对同一台 Windows 后端',
      '仅在确认后端和账号未更换时继续。将把原设备配对证明经 HTTPS 交给内置的 ${client.origin} 核对，继续使用 $archive 下的录音。不会上传录音或自动开麦。',
      '验证本机身份',
    )) {
      return;
    }
    final ok = await waitForUser(
      () async =>
          await bridge.invokeMethod<bool>('authenticate', {
            ...oldScope,
            'device': original['device_id'],
            'reason': '恢复原设备的本地录音关联',
          }) ==
          true,
    );
    if (ok != true || !mounted || client != api || active || device != null) {
      return;
    }
    final verified = await client.mediaRequest('fleet/enroll', {
      'name': '$platform 手机',
      'platform': client.platform,
      'restore': original['device_id'],
      'device_key': original['device_key'],
    });
    if (verified['device_id'] != original['device_id'] || client != api) return;
    final binding = {...verified, 'archive_origin': archive};
    await bridge.invokeMethod<void>('remember', {
      ...scope,
      'binding': jsonEncode(binding),
    });
    device = binding;
    enrolled = true;
    needsProof = false;
    await sync();
  }

  Future<void> enroll() async {
    final client = api!;
    final saved = await client.mediaRequest('fleet/enroll', {
      'name': '$platform 手机',
      'platform': client.platform,
      if (device?['device_key'] != null) 'device_key': device!['device_key'],
    });
    await bridge.invokeMethod<void>('remember', {
      ...scope,
      'origin': client.origin,
      'binding': jsonEncode({
        ...saved,
        if (device?['archive_origin'] != null)
          'archive_origin': device!['archive_origin'],
      }),
    });
    device = {...?device, ...saved};
    enrolled = true;
  }

  Future<void> fleetState() async {
    Json? disk;
    try {
      disk = await bridge.invokeMapMethod<String, dynamic>(
        'fleetStorage',
        scope,
      );
    } on PlatformException {
      disk = {'status': 'failed'};
    }
    final state = await api!.mediaRequest('fleet/state', {
      'storage': {
        ...?disk,
        'observed_ms': DateTime.now().millisecondsSinceEpoch,
        if (disk == null) 'status': 'unsupported',
        if (status['mine'] == true &&
            status['reliable'] is int &&
            status['reliable'] > 0)
          'last_write_ms': status['reliable'],
      },
    });
    if (state['role'] != device!['role'] ||
        state['self'] != device!['device_id']) {
      throw ApiError('role_changed', '设备权限已变化，请刷新。');
    }
    fleet = state;
    for (final id in exchanges.keys.toList()) {
      final job = exchanges[id]!;
      if (job['expires_ms'] <= DateTime.now().millisecondsSinceEpoch ||
          (!chief &&
              access(state['self'], id)?['revision'] != job['revision'])) {
        if (job['purpose'] == 'history') {
          playbackLease.cancel();
          await bridge.invokeMethod<void>('stopPlayback');
        }
        exchanges.remove(id);
      }
    }
    api!.publicEntry = state['public'] == true;
    if (api!.publicEntry) api!.rtc = openRtc;
    final playing = listener;
    if (playing != null && !chief) {
      if (access(fleet!['self'], playing.device['device_id']) == null) {
        await endListening();
      } else if (playing.saving && !hasRight(playing.device, 'save')) {
        await playing.toggleSave(false);
      }
    }
  }

  void resetErase() {
    indexed.clear();
    if (eraseAllowed) {
      unawaited(
        bridge
            .invokeMethod<void>('allowErase', {'allow': false})
            .catchError((_) {}),
      );
    }
    eraseAllowed = false;
  }

  Future<void> consent(bool value) async {
    if (value &&
        (!await confirm(
              '允许主控逐段删除？',
              '仅共享本机已封存的片段编号、版本、时间和大小。主控可在本机在线时验证身份并逐段删除原音，删除无法撤回。重新登录或重启后需再次授权。',
              '继续验证',
            ) ||
            !await authenticate('允许主控逐段删除'))) {
      return;
    }
    await bridge.invokeMethod<void>('allowErase', {...scope, 'allow': value});
    eraseAllowed = false;
    indexed.clear();
    try {
      await api!.mediaRequest('fleet/consent', {
        'allow': value,
        'confirm': true,
      });
      eraseAllowed = value;
    } catch (_) {
      await bridge.invokeMethod<void>('allowErase', {'allow': false});
      rethrow;
    }
    await sync();
  }

  Future<void> reconcileErases() async {
    final client = api!;
    final snapshot = scope;
    final pending = await client.mediaRequest('fleet/reconcile');
    for (final job in (pending['items'] as List).cast<Json>()) {
      if (!mounted ||
          locked ||
          api != client ||
          scope['device'] != snapshot['device']) {
        return;
      }
      final receipt = await bridge.invokeMapMethod<String, dynamic>(
        'eraseResult',
        {
          ...snapshot,
          'command': job['id'],
          'clip': job['clip'],
          'version': job['version'],
        },
      );
      final result = receipt?['result'];
      if (result != 'success' && result != 'failed') continue;
      await client.mediaRequest('fleet/result', {
        'id': job['id'],
        'result': result,
        'completed_ms': receipt?['completed_ms'],
      });
      if (result == 'success') indexed.remove(job['clip']);
    }
  }

  Future<void> syncIndex() async {
    if (!eraseAllowed) {
      if (own['allow_erase'] == true) {
        await api!.mediaRequest('fleet/consent', {
          'allow': false,
          'confirm': true,
        });
      }
      return;
    }
    if (own['allow_erase'] != true) {
      resetErase();
      return;
    }
    final snapshot = scope;
    final rows = await bridge.invokeListMethod('clips', {
      ...snapshot,
      'kind': 'monitor',
      'from': 0,
      'until': DateTime.now().millisecondsSinceEpoch + 1,
    });
    final changes = <Json>[];
    final clips = <String, Json>{};
    for (final raw in rows ?? []) {
      final row = Json.from(raw);
      if (!const {
            'complete',
            'tail',
            'interrupted',
            'recovered',
          }.contains(row['state']) ||
          row['bytes'] <= 0 ||
          row['samples'] <= 0) {
        continue;
      }
      final id = row['id'] as String;
      clips[id] = row;
      final version = clipVersion(row);
      if (indexed[id] != version) {
        changes.add({
          'clip': id,
          'version': version,
          'start_ms': row['start'],
          'end_ms': row['end'],
          'bytes': row['bytes'],
        });
      }
    }
    // 每次只同步一个有界批次，优先保证下一次采集报告。
    final batch = changes.take(500).toList();
    final reply = await api!.mediaRequest('fleet/index', {
      'items': batch,
      'role_version': snapshot['role_version'],
    });
    for (final item in batch) {
      indexed[item['clip']] = item['version'];
    }
    for (final job in (reply['requests'] as List).cast<Json>()) {
      final row = clips[job['clip']];
      if (!eraseAllowed ||
          locked ||
          !mounted ||
          scope['role_version'] != snapshot['role_version'] ||
          row == null ||
          clipVersion(row) != job['version']) {
        continue;
      }
      final command = <String, dynamic>{
        'id': job['id'],
        'clip': job['clip'],
        'version': job['version'],
        'confirm': true,
      };
      await api!.mediaRequest('fleet/received', command);
      final go = await api!.mediaRequest('fleet/execute', command);
      int? completed;
      String outcome = 'failed';
      if (eraseAllowed &&
          mounted &&
          !locked &&
          go['id'] == job['id'] &&
          go['clip'] == row['id'] &&
          go['version'] == clipVersion(row)) {
        try {
          final receipt = await bridge.invokeMapMethod<String, dynamic>(
            'remoteErase',
            {
              ...snapshot,
              ...row,
              'command': job['id'],
              'version': job['version'],
              'expires': DateTime.parse(go['expires_at'])
                  .millisecondsSinceEpoch,
            },
          );
          outcome = receipt?['result'] as String? ?? 'unknown';
          completed = receipt?['completed_ms'] as int?;
        } on PlatformException {
          outcome = 'unknown';
        }
      }
      await api!.mediaRequest('fleet/result', {
        'id': go['id'],
        'result': outcome,
        'completed_ms': completed,
      });
      if (outcome == 'success') {
        indexed.remove(job['clip']);
        await fleetState();
      }
    }
  }

  Future<List<String>?> fields(
    String title,
    List<String> labels, {
    bool hidden = true,
    List<String>? initial,
  }) async {
    final values = List.generate(labels.length, (i) => initial?[i] ?? '');
    return showDialog<List<String>>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (int i = 0; i < labels.length; i++)
              TextFormField(
                initialValue: values[i],
                obscureText: hidden,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(labelText: labels[i]),
                onChanged: (v) => values[i] = v,
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, values),
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }

  Future<void> showRecovery(Json data) async {
    if (data['recovery_code'] == null || !mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('请离线保管主控恢复码'),
        scrollable: true,
        content: SelectableText(
          '仅显示这一次。遗失主控时需密码与此码。不要发给他人。\n\n${data["recovery_code"]}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('已妥善保管'),
          ),
        ],
      ),
    );
  }

  Future<void> claim() async {
    final recovery = fleet!['has_master'] == true;
    final values = await fields(recovery ? '恢复主控并撤销其他会话' : '设定本机为唯一主控', [
      '当前密码',
      if (recovery) '恢复码',
    ]);
    if (values == null || !mounted) return;
    if (active) {
      note = '请先停止并封存本机任务。';
      return;
    }
    final result = await api!.mediaRequest('fleet/claim', {
      'password': values.first,
      'confirm': true,
      if (recovery) 'recovery_code': values.last,
    });
    await showRecovery(result);
    await sync();
  }

  Future<void> respond(Json invitation, bool accept) async {
    if (accept) {
      if (!await confirm(
        '确认改为${roleName(invitation["proposed_role"])}？',
        '先结束本机播放、传输及录音并封存，角色变更不会开启麦克风。',
        '确认并继续',
      )) {
        return;
      }
      if (this.protected && !await authenticate(active ? '停止本机录音' : '确认角色变更')) {
        return;
      }
      if (active) {
        if (status['mine'] != true) {
          note = '请先停止其他任务。';
          return;
        }
        await stop();
      }
      closeTransfer();
      await endListening();
      await bridge.invokeMethod<void>('stopPlayback');
    }
    final result = await api!.mediaRequest('fleet/respond', {
      'proposal': invitation['proposal'],
      'accept': accept,
      'stopped': !active,
    });
    await showRecovery(result);
    await sync();
  }

  Future<void> assign(Json target, String value) async {
    final sensitive = value == 'controller' || value == 'pending';
    final title =
        '${target["name"]} · ${value == "pending" ? "撤销权限" : roleName(value)}';
    final proof = sensitive ? await fields(title, ['当前密码']) : null;
    if (sensitive && proof == null || !mounted) return;
    if (!await confirm(
      title,
      value == 'pending'
          ? '立即撤销该设备网络权限，保留其本机录音。'
          : '由目标设备在 5 分钟内本人确认。交接主控会撤销旧主控会话和已授权限。',
      '继续',
    )) {
      return;
    }
    await api!.mediaRequest('fleet/assign', {
      'target': target['id'],
      'version': target['role_version'],
      'role': value,
      'confirm': true,
      if (proof != null) 'password': proof.first,
    });
    await sync();
  }

  Future<void> rights(Json target, Json source) async {
    final grant = access(target['id'], source['id']);
    bool save = grant?['save'] == true,
        history = grant?['history'] == true,
        export = grant?['allow_export'] == true;
    final now = DateTime.now();
    String from = DateTime.fromMillisecondsSinceEpoch(
      (grant?['start_ms'] ?? 0) > 0
          ? grant!['start_ms']
          : now.millisecondsSinceEpoch - 3600000,
    ).toString().substring(0, 16);
    String to = DateTime.fromMillisecondsSinceEpoch(
      (grant?['end_ms'] ?? 0) > 1
          ? grant!['end_ms']
          : now.millisecondsSinceEpoch,
    ).toString().substring(0, 16);
    String duration = '60';
    final apply = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: Text('${target["name"]} 收听 ${source["name"]}'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('默认仅实时收听。修改后需重新连接。'),
              TextFormField(
                initialValue: duration,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '有效分钟（1–43200）'),
                onChanged: (v) => duration = v,
              ),
              CheckboxListTile(
                value: save,
                title: const Text('保存实收副本'),
                onChanged: (v) => update(() => save = v!),
              ),
              CheckboxListTile(
                value: history,
                title: const Text('回听历史'),
                onChanged: (v) => update(() => history = v!),
              ),
              CheckboxListTile(
                value: export,
                title: const Text('导出历史'),
                onChanged: (v) => update(() => export = v!),
              ),
              if (history || export) ...[
                TextFormField(
                  initialValue: from,
                  decoration: const InputDecoration(labelText: '本地起始时间'),
                  onChanged: (v) => from = v,
                ),
                TextFormField(
                  initialValue: to,
                  decoration: const InputDecoration(labelText: '本地结束时间'),
                  onChanged: (v) => to = v,
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            if (grant != null)
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('撤销'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确认授权'),
            ),
          ],
        ),
      ),
    );
    if (apply == null) return;
    final minutes = int.tryParse(duration) ?? 0;
    final start = DateTime.tryParse(from)?.millisecondsSinceEpoch ?? 0;
    final end = DateTime.tryParse(to)?.millisecondsSinceEpoch ?? 0;
    if (apply &&
        (minutes < 1 ||
            minutes > 43200 ||
            (history || export) && (start <= 0 || start >= end))) {
      note = '请核对授权分钟数和起止时间。';
      return;
    }
    await api!.mediaRequest('fleet/grant', {
      'listener': target['id'],
      'source': source['id'],
      'minutes': apply ? minutes : 0,
      'confirm': true,
      if (apply) ...{
        'save': save,
        'history': history,
        'allow_export': export,
        if (history || export) ...{'start_ms': start, 'end_ms': end},
      },
    });
    await sync();
  }

  Future<void> checkReceipts() async {
    final input = await fields('只读查询原机删除回执', ['命令号，留空查最近 50 条'], hidden: false);
    if (input == null || !mounted || !chief) return;
    final id = input.single.trim();
    final suffix = id.isEmpty
        ? ''
        : '?command_id=${Uri.encodeQueryComponent(id)}';
    final data = await api!.mediaRequest('fleet/receipts$suffix');
    if (!mounted || !chief) return;
    final results = (data['items'] as List).cast<Json>();
    await showDialog<void>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('删除回执 · 只读'),
        children: [
          if (results.isEmpty) const ListTile(title: Text('未找到对应命令')),
          for (final row in results)
            ListTile(
              title: Text(
                '${row["name"]} · ${eraseState(row["state"])}${row["reason"] == "late" ? " · 迟到回执" : ""}',
              ),
              subtitle: SelectableText(
                '命令 ${row["id"]}\n片段 ${row["clip"]}\n发送 ${stamp(row["sent_at"])} · 期限 ${stamp(row["expires_at"])}\n原机完成 ${row["completed_ms"] == null ? "未知" : stamp(row["completed_ms"])} · 服务记录 ${stamp(row["closed_at"])}',
              ),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> remoteArchive(Json source) async {
    String before = '';
    while (mounted) {
      final res = await api!.mediaRequest(
        'fleet/archive/${source["id"]}$before',
      );
      final items = (res['items'] as List).cast<Json>();
      if (!mounted) return;
      final item = await showDialog<Json>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text('${source["name"]} · 已封存原音'),
          children: [
            if (items.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('尚无索引。请在原机确认远删许可并保持在线。'),
              ),
            for (final row in items)
              ListTile(
                title: Text(
                  '${stamp(row["start_ms"])} · ${diskSize(row["bytes"])}',
                ),
                subtitle: Text(
                  '${row["clip"]} · 版本 ${row["version"].substring(0, 12)}\n${row["removed_at"] != null ? "原机已确认删除" : eraseState(row["state"])}'
                  '${row["id"] == null ? "" : "\n命令 ${row["id"]} · 期限 ${stamp(row["expires_at"])} · 回执 ${stamp(row["closed_at"])}"}',
                ),
                trailing:
                    source['online'] == true &&
                        source['allow_erase'] == true &&
                        row['removed_at'] == null &&
                        const {null, "failed", "expired"}.contains(row["state"])
                    ? IconButton(
                        tooltip: '删除此段',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => Navigator.pop(ctx, row),
                      )
                    : null,
              ),
            if (items.length == 100)
              TextButton(
                onPressed: () => Navigator.pop(ctx, <String, dynamic>{}),
                child: const Text('更早的片段'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
      if (item == null || !mounted) return;
      if (item.isEmpty) {
        before = '?before=${items.last["start_ms"]}';
        continue;
      }
      final values = await fields('逐段验证身份', ['当前密码']);
      if (values == null || !mounted) return;
      if (!await confirm(
        '从 ${source["name"]} 删除此段？',
        '${stamp(item["start_ms"])} 至 ${stamp(item["end_ms"])} · ${diskSize(item["bytes"])}\n${item["clip"]}\n删除不可撤销。其他副本和已导出文件仍保留。',
        '确认删除原音',
      )) {
        return;
      }
      await api!.mediaRequest('fleet/erase', {
        'id': requestId(),
        'source': source['id'],
        'clip': item['clip'],
        'version': item['version'],
        'password': values.first,
        'confirm': true,
      });
      note = '已发送，请稍后重新查看原机回执。未确认前请勿重复操作。';
      return;
    }
  }

  String eraseState(dynamic state) => switch (state) {
    'success' => '原机确认已删除',
    'sent' => '已发送，待原机接收',
    'received' => '原机已接收',
    'running' => '执行中',
    'unknown' => '结果未知，请在原机核对',
    'failed' => '失败',
    'expired' => '已失效',
    _ => '上次上报的片段',
  };

  List<Widget> fleetControls() {
    final current = own;
    final sources = nodes.where(
      (n) => n['role'] == 'monitor' && n['revoked_at'] == null,
    );
    return [
      if (current['proposal'] != null)
        Surface(
          child: Column(
            children: [
              Text(
                '主控邀请本机成为${roleName(current["proposed_role"])}，${stamp(current["deadline"])} 前有效。',
              ),
              Wrap(
                children: [
                  TextButton(
                    onPressed: () => perform(() => respond(current, false)),
                    child: const Text('拒绝'),
                  ),
                  TextButton(
                    onPressed: () => perform(() => respond(current, true)),
                    child: const Text('核对并接受'),
                  ),
                ],
              ),
            ],
          ),
        ),
      if (device!['role'] == 'pending') ...[
        const Text('等待主控安排。请在本机核对设备后确认，录音还需手动开启。'),
        TextButton(
          onPressed: () => perform(claim),
          child: Text(
            fleet!['has_master'] == true ? '遗失主控 · 使用恢复码' : '将本机设为唯一主控',
          ),
        ),
      ],
      TextButton(
        onPressed: () => perform(() async {
          final name = await fields(
            '修改本机名称',
            ['设备名称'],
            hidden: false,
            initial: [current['name']],
          );
          if (name == null) return;
          await api!.mediaRequest('fleet/name', {'name': name.first.trim()});
          await sync();
        }),
        child: const Text('修改本机名称'),
      ),
      if (device!['role'] == 'monitor')
        SwitchListTile(
          value: eraseAllowed,
          title: const Text('允许主控逐段删除'),
          subtitle: const Text('限本次运行、原机在线且已封存的文件'),
          onChanged: (v) => perform(() => consent(v)),
        ),
      if (chief)
        TextButton(
          onPressed: () => perform(checkReceipts),
          child: const Text('查询删除回执'),
        ),
      if (chief)
        ExpansionTile(
          title: Text('账号设备与存储 · ${nodes.length}'),
          children: [
            for (final item in (fleet!['unregistered'] as List? ?? []))
              Text(
                '已登录待登记 · ${item["client"]} · ${item["device_id"].substring(0, 8)} · ${item["sessions"]} 个会话 · ${stamp(item["last_login"])} · 尚无设备授权',
              ),
            for (final row in nodes)
              ExpansionTile(
                title: Text('${row["name"]} · ${roleName(row["role"])}'),
                subtitle: Text(
                  '${row["platform"]} · ${row["id"] == fleet!["self"] ? "本机 · " : ""}${row["revoked_at"] != null
                      ? "已解绑"
                      : row["online"] == true
                      ? "在线"
                      : "离线"} · 会话 ${row["sessions"]}',
                ),
                children: [
                  Text(
                    '编号 ${row["id"]}\n登记 ${stamp(row["paired_at"])}\n最近活动 ${stamp(row["last_seen"])}\n最后报告 ${stamp(row["last_report"])}\n最近写入 ${stamp(row["last_write"] ?? row["storage"]?["last_write_ms"])}\n最近异常 ${issue(row["last_issue"])}',
                  ),
                  Text(
                    '${row["platform"] == "web" ? "站点配额估值" : "磁盘"} · ${row["storage"] == null
                        ? "尚未上报"
                        : row["storage"]["status"] == "failed"
                        ? "采样失败，保留上次样本"
                        : row["storage"]["status"] == "unsupported"
                        ? "不支持"
                        : (row["storage"]["available"] ?? 1073741824) < 104857600
                        ? "低空间"
                        : "采样"} ${stamp(row["storage"]?["observed_ms"])} · 接收 ${stamp(row["sampled_at"])}\n总计 ${diskSize(row["storage"]?["capacity"])} · 可用 ${diskSize(row["storage"]?["available"])}\n已用 ${diskSize(row["storage"]?["used"])} · 录音 ${diskSize(row["storage"]?["recordings"])}',
                  ),
                  if (row['proposal'] != null)
                    TextButton(
                      onPressed: () => perform(() async {
                        await api!.mediaRequest('fleet/cancel', {
                          'target': row['id'],
                          'proposal': row['proposal'],
                          'confirm': true,
                        });
                        await sync();
                      }),
                      child: Text(
                        '取消指派${roleName(row["proposed_role"])}，保留原角色',
                      ),
                    ),
                  if (row['id'] != fleet!['self'] &&
                      row['revoked_at'] == null) ...[
                    Wrap(
                      children: [
                        for (final role in [
                          'listener',
                          if (row['platform'] != 'web') 'monitor',
                          'controller',
                          'pending',
                        ])
                          if (row['role'] != role ||
                              role == 'pending' && row['proposal'] != null)
                            TextButton(
                              onPressed: () => perform(() => assign(row, role)),
                              child: Text(
                                role == 'pending'
                                    ? '撤销权限'
                                    : role == 'controller'
                                    ? '交接主控'
                                    : '安排${roleName(role)}',
                              ),
                            ),
                        if (row['role'] == 'monitor')
                          TextButton(
                            onPressed: () => perform(() => remoteArchive(row)),
                            child: const Text('原机录音与删除回执'),
                          ),
                      ],
                    ),
                    if (row['role'] == 'listener')
                      for (final source in sources)
                        TextButton(
                          onPressed: () => perform(() => rights(row, source)),
                          child: Text(
                            '${source["name"]} · ${access(row["id"], source["id"]) == null ? "授权收听" : "修改或撤销"}',
                          ),
                        ),
                  ],
                ],
              ),
          ],
        ),
    ];
  }
}
