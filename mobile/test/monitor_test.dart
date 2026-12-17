import 'package:flutter_test/flutter_test.dart';
import 'package:roomguard_monitor/monitor.dart';

Monitor prepared() => Monitor()
  ..confirmPairing()
  ..respondToPermission(true);

void main() {
  test('权限、配对和重连都不能代替主动启动', () {
    final m = Monitor()
      ..beginLocally()
      ..respondToPermission(true);
    expect(m.running || m.permitted, false);
    m.confirmPairing();
    m.respondToPermission(false);
    m.beginLocally();
    expect(m.running, false);
    m.respondToPermission(true);
    m.setOffline(true);
    m.setOffline(false);
    m.advance(30);
    expect(m.running, false);
    expect(m.lastInput, isNull);
    expect(m.lastWrite, isNull);
  });

  test('先有输入再有写入，心跳、输入、写入独立推进', () {
    final m = prepared()..beginLocally();
    final start = m.now;
    expect(m.state, '等待音频输入');
    m.advance(1);
    expect(m.hasInput, true);
    expect(m.writing, false);
    m.advance(1);
    expect(m.writing, true);
    m.advance(5);
    expect(m.lastInput, start + 7);
    expect(m.lastWrite, start + 2);
    expect(m.lastReport, start);
    m.advance(8);
    expect(m.lastReport, start + 15);
    expect(m.lastWrite, start + 15);
  });

  test('离线不刷新最后报告，写入可继续，恢复连接不重启会话', () {
    final m = prepared()
      ..beginLocally()
      ..advance(1)
      ..advance(1)
      ..setOffline(true);
    final last = m.lastReport;
    m.advance(1800);
    expect(m.lastReport, last);
    expect(m.lastWrite, m.now);
    m.setOffline(false);
    expect(m.elapsed, 1802);
    expect(m.lastReport, m.now);
    m.stopLocally(verified: false);
    m.setOffline(true);
    m.setOffline(false);
    expect(m.running, false);
  });

  test('空间不足保留可靠时间，清理后等待下一次成功写入', () {
    final m = prepared()
      ..beginLocally()
      ..advance(1)
      ..advance(1);
    final previous = m.lastWrite;
    m.setFull(true);
    m.advance(20);
    expect(m.lastInput, m.now);
    expect(m.lastWrite, previous);
    expect(m.writing, false);
    m.setFull(false);
    expect(m.writing, false);
    m.advance(1);
    expect(m.writing, true);
    expect(m.lastWrite, m.now);
    m.setFull(true);
    m.advance(6);
    m.stopLocally(verified: false);
    expect(m.lastWrite, m.now - 6);
  });

  test('仅解除空间故障就停止，不把停止时刻当作写入凭证', () {
    final m = prepared()
      ..beginLocally()
      ..advance(1)
      ..advance(1);
    final previous = m.lastWrite;
    m.setFull(true);
    m.advance(45);
    m.setFull(false);
    m.stopLocally(verified: false);
    expect(m.lastWrite, previous);
  });

  test('采集中断保留证据，原会话恢复需重新看到输入与写入', () {
    final m = prepared()
      ..beginLocally()
      ..advance(1)
      ..advance(1);
    final previous = (m.lastInput, m.lastWrite);
    m.setInterrupted(true);
    m.advance(60);
    expect((m.lastInput, m.lastWrite), previous);
    m.setInterrupted(false);
    m.advance(1);
    expect(m.hasInput, true);
    expect(m.writing, false);
    m.advance(1);
    expect(m.writing, true);
    m.systemStop(revoke: true);
    m.setInterrupted(false);
    m.respondToPermission(true);
    expect(m.running, false);
  });

  test('本机未同意时拒绝远程锁定，同意后要收到回执', () {
    final m = prepared()..requestRemoteLock();
    expect(m.locked, false);
    expect(m.receipt, LockReceipt.rejected);
    m.change(Setting.remoteLock, verified: false);
    m.setOffline(true);
    m.requestRemoteLock();
    expect(m.receipt, LockReceipt.unavailable);
    expect(m.locked, false);
    m.setOffline(false);
    m.requestRemoteLock();
    expect(m.locked, true);
    expect(m.receipt, LockReceipt.pending);
    m.advance(2);
    expect(m.receipt, LockReceipt.locked);
    m.beginLocally();
    expect(m.running, false);
    m.unlock(verified: true);
    expect(m.running, false);
  });

  test('锁定、验证失败、改设置和解锁不影响监测', () {
    final m = prepared()
      ..beginLocally()
      ..change(Setting.protectedStop, verified: false)
      ..lockLocally();
    m.advance(1);
    m.advance(1);
    expect(m.writing, true);
    m.change(Setting.quiet, verified: true);
    m.unlock(verified: false);
    m.stopLocally(verified: false);
    expect(m.locked, true);
    expect(m.quiet, false);
    expect(m.running, true);
    m.unlock(verified: true);
    m.change(Setting.quiet, verified: false);
    expect(m.quiet, false);
    m.change(Setting.quiet, verified: true);
    expect(m.quiet, true);
    expect(m.running, true);
    m.lockLocally();
    m.stopLocally(verified: true);
    expect(m.running, false);
    expect(m.locked, true);
    m.unlock(verified: true);
    expect(m.running, false);
  });

  for (final revoke in [true, false]) {
    test('锁定并保护时仍接受系统${revoke ? "撤权" : "停止"}，不重开', () {
      final m = prepared()
        ..beginLocally()
        ..change(Setting.protectedStop, verified: false)
        ..lockLocally();
      m.systemStop(revoke: revoke);
      m.advance(30);
      expect(m.running, false);
      expect(m.permitted, !revoke);
      m.unlock(verified: true);
      m.respondToPermission(true);
      m.advance(5);
      expect(m.running, false);
    });
  }
}
