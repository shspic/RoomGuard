import 'package:flutter_test/flutter_test.dart';
import 'package:roomguard/api.dart';
import 'package:roomguard/models.dart';

Map<String, dynamic> device({String capture = 'STOPPED', bool current = true, String? session}) => {
  'device_id': 'synthetic-device', 'name': '合成状态样本', 'platform': 'android',
  'state': capture == 'STOPPED' ? 'STOPPED' : 'MONITORING_ONLINE',
  'actual_is_current': current, 'capture_session_id': session,
  'last_received_at': 1000, 'last_report': {'capture': capture, 'microphone': 'GRANTED'},
};

void main() {
  test('服务不可达时保留旧信息但不显示仍在采集', () {
    final active = GuardDevice.fromJson(device(capture: 'CAPTURING', session: 'session-a'));
    expect(active.label(stale: true), '状态未知');
    expect(active.captureSession, 'session-a');
  });
  test('已停止或陈旧设备不提供恢复采集入口', () {
    expect(GuardDevice.fromJson(device(session: 'old-session')).canRequestRecovery, isFalse);
    expect(GuardDevice.fromJson(device(capture: 'CAPTURING', current: false, session: 'session-a')).canRequestRecovery, isFalse);
  });
  test('未配置会话不能恢复采集', () {
    expect(GuardDevice.fromJson(device(capture: 'CAPTURING')).canRequestRecovery, isFalse);
  });
  test('服务地址禁止明文发布连接和夹带凭据', () {
    for (final address in ['http://example.com', 'https://user:secret@example.com', 'https://example.com?token=secret']) {
      expect(() => GuardApi(address), throwsA(isA<ApiFailure>()));
    }
    final api = GuardApi('https://example.com');
    expect(api.authenticated, isFalse);
    api.close();
  });
}
