const stateLabels = {
  'UNKNOWN': '状态未知', 'DEVICE_UNREACHABLE': '设备失联',
  'STOPPED': '已确认停止', 'CAPTURE_INTERRUPTED': '采集被打断',
  'PERMISSION_REQUIRED': '需处理麦克风权限',
  'MONITORING_LOCAL': '本地采集中', 'MONITORING_ONLINE': '最近确认采集中',
  'STREAMING': '设备报告正在传输', 'RECONNECTING': '连接恢复中',
};
const commandLabels = {
  'SENT': '已发送，等待设备接收', 'RECEIVED': '设备已接收',
  'EXECUTING': '设备正在执行', 'SUCCEEDED': '设备已回传成功',
  'FAILED': '设备执行失败', 'TIMED_OUT': '等待设备结果超时',
};
const eventLabels = {
  'DEVICE_UNREACHABLE': '设备连接异常', 'SUDDEN_LOUD': '突发高音量',
  'IMPACT': '疑似撞击声', 'SUSPECTED_GLASS_BREAK': '疑似玻璃破碎声',
  'CONTINUOUS_NOISE': '持续异常噪声',
};

class GuardDevice {
  GuardDevice.fromJson(Map<String, dynamic> data)
      : id = data['device_id'] as String,
        name = data['name'] as String,
        platform = data['platform'] as String,
        state = data['state'] as String,
        actualIsCurrent = data['actual_is_current'] == true,
        captureSession = data['capture_session_id'] as String?,
        receivedAt = (data['last_received_at'] as num?)?.toDouble(),
        report = data['last_report'] as Map<String, dynamic>?;
  final String id, name, platform, state;
  final bool actualIsCurrent;
  final String? captureSession;
  final double? receivedAt;
  final Map<String, dynamic>? report;

  String label({required bool stale}) => stale ? '状态未知' : stateLabels[state] ?? '状态未知';
  bool get canRequestRecovery => actualIsCurrent && captureSession != null &&
      report?['microphone'] == 'GRANTED' &&
      ['CAPTURING', 'INTERRUPTED'].contains(report?['capture']);
}

String showTime(num? seconds) {
  if (seconds == null) return '尚未收到报告';
  return DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round())
      .toLocal().toString().split('.').first;
}
