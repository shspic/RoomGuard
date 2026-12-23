part of '../live_main.dart';

// 取件只保留短期申请编号和片段索引。音频按本人当次操作逐段取回，播放不建立录音副本。
extension _Fetched on _HomeState {
  Future<void> stopHistoryPlayer() async {
    // 原生停播成功后才解除续期保护。切片时保留原机批准的取件清单。
    await bridge.invokeMethod<void>('stopPlayback');
    playbackLease.cancel();
  }

  Future<void> stopFetched() async {
    final wasPlaying = playbackLease.clip != null;
    playbackLease.cancel();
    if (!wasPlaying &&
        !exchanges.values.any((item) => item['purpose'] == 'history')) {
      return;
    }
    exchanges.removeWhere((_, item) => item['purpose'] == 'history');
    try {
      await bridge.invokeMethod<void>('stopPlayback');
    } on PlatformException {
      note = '历史授权已结束，请核对本机播放状态。';
    }
  }

  Future<void> requestHistory(Json source, String purpose) async {
    final id = source['device_id'];
    final grant = access(fleet!['self'], id);
    final now = DateTime.now().millisecondsSinceEpoch;
    final until = chief ? now : grant?['end_ms'] as int?;
    if (until == null || until <= 0) return;
    var from = until - 900000;
    if (!chief && from < grant!['start_ms']) from = grant['start_ms'];
    final input = await fields(
      '向 ${source["name"]} 申请${purpose == "export" ? "导出" : "回听"}',
      ['起点（本地时间）', '终点（最长一小时）'],
      hidden: false,
      initial: [stamp(from), stamp(until)],
    );
    if (input == null || !mounted) return;
    final start = DateTime.tryParse(input.first)?.millisecondsSinceEpoch ?? 0;
    final end = DateTime.tryParse(input.last)?.millisecondsSinceEpoch ?? 0;
    if (start <= 0 ||
        end <= start ||
        end - start > 3600000 ||
        (!chief && (start < grant!['start_ms'] || end > grant['end_ms']))) {
      note = '请核对起止时间和授权范围。';
      return;
    }
    if (!await confirm(
      '提交给原机确认？',
      '${source["name"]} · ${stamp(start)} 至 ${stamp(end)}。经 ${api!.origin} 入口和后端临时中转至本机。原机确认前不传录音。',
      '提交',
    )) {
      return;
    }
    final reply = await api!.mediaRequest('devices/$id/reviews', {
      'purpose': purpose,
      'confirm': true,
      'start_ms': start,
      'end_ms': end,
    });
    final untilGrant = grant == null
        ? null
        : DateTime.parse(grant['expires_at']).millisecondsSinceEpoch;
    exchanges[id] = {
      ...reply,
      'revision': grant?['revision'],
      if (untilGrant != null && untilGrant < reply['expires_ms'])
        'expires_ms': untilGrant,
    };
  }

  Future<void> updateHistory(String id) async {
    final current = exchanges[id]!;
    final reply = await api!.mediaRequest(
      'devices/$id/reviews/${current["id"]}',
    );
    if (exchanges[id]?['id'] != current['id']) return;
    exchanges[id] = {
      ...reply,
      'revision': current['revision'],
      'expires_ms': current['expires_ms'],
    };
  }

  Future<void> fetchPart(Json source, Json job, Json clip) async {
    final id = source['device_id'] as String;
    final export = job['purpose'] == 'export';
    if (!hasRight(source, export ? 'allow_export' : 'history')) return;
    final args = {
      ...scope,
      'source': id,
      'id': clip['id'],
      'kind': 'copy',
      'from': clip['start_ms'],
      'until': clip['end_ms'],
    };
    if (export) {
      if (!await confirm(
        '导出到本机所选位置？',
        '${source["name"]} · ${stamp(clip["start_ms"])} 至 ${stamp(clip["end_ms"])}。将保存未加密 WAV，之后撤权无法收回。',
        '选择位置',
      )) {
        return;
      }
      if (await bridge.invokeMethod<bool>('pickExport', args) != true) return;
    } else {
      if (active) {
        note = '请先结束本机录音再播放历史。';
        return;
      }
      if (listener?.enabled == true) {
        if (!await confirm('切换到历史回听？', '将封存当前副本并结束实时收听。', '确认')) return;
        await endListening();
      }
      if (playbackLease.clip != null) await stopHistoryPlayer();
      if (!mounted || locked || exchanges[id]?['id'] != job['id']) return;
    }
    final client = api!;
    final bytes = await client.readApproved(id, job['id'], clip['id']);
    try {
      Future<void> check() async {
        if (api != client || locked || exchanges[id]?['id'] != job['id']) {
          throw ApiError('ended', '本次取件已结束。');
        }
        final data = await client.mediaRequest(
          'devices/$id/reviews/${job["id"]}',
        );
        if (data['id'] != job['id'] || data['complete'] != true) {
          throw ApiError('ended', '回听授权已失效。');
        }
      }

      await check().timeout(const Duration(seconds: 3));
      if (!mounted ||
          locked ||
          scope['role_version'] != args['role_version'] ||
          exchanges[id]?['id'] != job['id'] ||
          !hasRight(source, export ? 'allow_export' : 'history') ||
          DateTime.now().millisecondsSinceEpoch >= job['expires_ms']) {
        return;
      }
      if (!export) {
        if (WidgetsBinding.instance.lifecycleState !=
            AppLifecycleState.resumed) {
          return;
        }
        playbackLease.start(
          clip['id'],
          Duration(
            milliseconds:
                job['expires_ms'] - DateTime.now().millisecondsSinceEpoch,
          ),
          check,
          playbackExpired,
        );
      }
      await bridge.invokeMethod<void>(export ? 'export' : 'play', {
        ...args,
        'received': bytes,
      });
      note = export ? '已写入所选位置。' : '已交给本机播放器。';
    } catch (_) {
      if (!export && playbackLease.clip == clip['id']) {
        await stopHistoryPlayer();
      }
      rethrow;
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  List<Widget> fetchControls(Json source) {
    final id = source['device_id'] as String;
    final job = exchanges[id];
    if (job == null) {
      return [
        Wrap(
          children: [
            if (hasRight(source, 'history'))
              TextButton(
                onPressed: () =>
                    perform(() => requestHistory(source, 'history')),
                child: const Text('申请历史回听'),
              ),
            if (hasRight(source, 'allow_export'))
              TextButton(
                onPressed: () =>
                    perform(() => requestHistory(source, 'export')),
                child: const Text('申请导出历史'),
              ),
          ],
        ),
      ];
    }
    final clips = (job['clips'] as List).cast<Json>().toList()
      ..sort((a, b) => a['start_ms'].compareTo(b['start_ms']));
    int cursor = job['start_ms'];
    final gaps = <String>[];
    for (final clip in clips) {
      if (clip['start_ms'] > cursor) {
        gaps.add('${stamp(cursor)} 至 ${stamp(clip["start_ms"])}');
      }
      if (clip['end_ms'] > cursor) cursor = clip['end_ms'];
    }
    if (cursor < job['end_ms']) {
      gaps.add('${stamp(cursor)} 至 ${stamp(job["end_ms"])}');
    }
    return [
      Text('申请 ${job["id"].substring(0, 8)} · ${stamp(job["expires_ms"])} 到期'),
      if (job['complete'] != true)
        TextButton(
          onPressed: () => perform(() => updateHistory(id)),
          child: const Text('待原机确认 · 刷新取件结果'),
        )
      else ...[
        for (final gap in gaps) Text('未取到 · $gap'),
        for (final clip in clips)
          TextButton(
            onPressed: () => perform(() => fetchPart(source, job, clip)),
            child: Text(
              '${job["purpose"] == "export" ? "导出" : "回听"} · ${stamp(clip["start_ms"])} 至 ${stamp(clip["end_ms"])}',
            ),
          ),
      ],
      if (status['playing'] != null)
        TextButton(
          onPressed: () => perform(stopHistoryPlayer),
          child: const Text('停止回听'),
        ),
      TextButton(
        onPressed: () => perform(() async {
          await stopHistoryPlayer();
          exchanges.remove(id);
          await api!.cancelReview(id, job['id']);
        }),
        child: const Text('结束取件'),
      ),
    ];
  }
}
