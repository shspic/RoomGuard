import 'client.dart';

String? observed(dynamic value) {
  if (value is! int || value > DateTime.now().millisecondsSinceEpoch) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(
    value,
    isUtc: true,
  ).toIso8601String();
}

Json monitorReport(Json status, String transmission, bool allowed) {
  final active =
      status['active'] == true &&
      status['mine'] == true &&
      status['session'] is String &&
      status['stopping'] != true &&
      status['kind'] != 'local';
  if (status['kind'] == 'local' || (status['active'] == true && !active)) {
    return {
      'session': null,
      'capture': 'unknown',
      'writing': 'unknown',
      'transmission': 'local_only',
      'last_reliable_write_at': null,
      'sound_alert': 'off',
      'share_allowed': false,
      'locked': status['locked'] == true,
      'lock_allowed': status['lockAllowed'] == true,
      'protected': status['protected'] == true,
    };
  }
  final reliable = observed(status['reliable']);
  return {
    'session': active ? status['session'] : null,
    'capture': status['capture'],
    'silence': status['capture'] == 'capturing' && status['silent'] == true,
    'input_at': observed(status['input']),
    'writing': status['writing'] == 'writing' && reliable == null
        ? 'unknown'
        : status['writing'],
    'transmission': active ? transmission : 'local_only',
    'last_reliable_write_at': reliable,
    'sound_alert': status['soundAlert'] != true
        ? 'off'
        : status['alertFailed'] == true
        ? 'failed'
        : active && status['capture'] == 'capturing'
        ? 'on'
        : 'off',
    'lock_allowed': status['lockAllowed'] == true,
    'locked': status['locked'] == true,
    'protected': status['protected'] == true,
    'share_allowed': active && allowed,
  };
}

const commandNames = {
  'query': '查询状态',
  'local_only': '仅本机存档',
  'resume': '恢复传输',
  'recover': '恢复故障',
  'lock': '锁定管理页',
  'stop': '停止监测',
};

Json proof(Json device) => {
  'device_key': device['device_key'],
  'role_version': device['role_version'],
};

/// 先领取一次性许可，再检查当前会话与期限。回执补传始终复用原结果。
class DeviceCommands {
  final _results = <String, Json>{};
  final _used = <String>{};

  void clear() {
    _results.clear();
    _used.clear();
  }

  Future<void> apply(
    RoomClient api,
    Json device,
    List commands,
    Future<String?> Function(String kind, String? session, DateTime expiry)
    execute,
  ) async {
    String path(String id) =>
        'devices/${device["device_id"]}/commands/$id/receipt';
    Future<void> finish(String id) async {
      try {
        await api.mediaRequest(path(id), _results[id]!);
      } on ApiError catch (e) {
        if (!{'terminal', 'command_missing', 'receipt_order'}.contains(e.code)) {
          rethrow;
        }
      }
      _results.remove(id);
    }

    for (final id in _results.keys.toList()) {
      await finish(id);
    }
    for (final command in commands.cast<Json>()) {
      final id = command['id'] as String;
      if (command['state'] != 'sent' || _used.contains(id)) continue;
      final body = {...proof(device), 'session': command['session']};
      final expiry = DateTime.parse(command['expires_at']);
      if (!expiry.isAfter(DateTime.now())) continue;
      final received = await api.mediaRequest(path(id), {
        ...body,
        'state': 'received',
      });
      if (received['id'] != id ||
          received['state'] != 'received' ||
          !expiry.isAfter(DateTime.now())) {
        continue;
      }
      final permit = await api.mediaRequest(path(id), {
        ...body,
        'state': 'running',
      });
      if (permit['id'] != id || permit['state'] != 'running') continue;
      _used.add(id);
      if (_used.length > 256) _used.remove(_used.first);
      final serverExpiry = DateTime.parse(permit['expires_at']);
      final deadline = serverExpiry.isBefore(expiry) ? serverExpiry : expiry;
      final kind = command['kind'] as String;
      String? reason;
      try {
        if (!deadline.isAfter(DateTime.now())) {
          reason = 'expired';
        } else if (!commandNames.containsKey(kind)) {
          reason = 'unsupported';
        } else {
          reason = await execute(kind, command['session'], deadline);
        }
      } catch (_) {
        reason = 'error';
      }
      _results[id] = {
        ...body,
        'state': reason == null ? 'success' : 'failed',
        'reason': ?reason,
      };
      await finish(id);
    }
  }
}
