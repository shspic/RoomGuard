import 'package:flutter/foundation.dart';

enum Setting { quiet, protectedStop, remoteLock, alerts }

enum LockReceipt { none, rejected, pending, locked, unavailable }

enum EndReason { local, permission, system }

String hms(int value) {
  final seconds = value % 86400;
  String digits(int n) => n.toString().padLeft(2, '0');
  return '${digits(seconds ~/ 3600)}:${digits(seconds ~/ 60 % 60)}:${digits(seconds % 60)}';
}

/// 本机演示专用。只有明确触发的本机开始操作能创建示例会话。
class Monitor extends ChangeNotifier {
  int now = 20 * 3600 + 16 * 60 + 32;
  int? _started;
  int? _ended;
  int? _firstFrame;
  int? lastInput;
  int? lastWrite;
  int? lastReport;
  int? _ackAt;
  bool paired = false;
  bool permitted = false;
  bool offline = false;
  bool interrupted = false;
  bool full = false;
  bool _waitingForWrite = false;
  bool locked = false;
  final _options = <Setting>{};
  LockReceipt receipt = LockReceipt.none;
  EndReason? endedBy;

  bool get running => _started != null;
  bool get hasInput => running && !interrupted && _firstFrame != null;
  bool get writing =>
      hasInput &&
      !full &&
      !_waitingForWrite &&
      lastWrite != null &&
      lastWrite! >= _firstFrame!;
  bool get protected => enabled(Setting.protectedStop);
  bool get quiet => enabled(Setting.quiet);
  int get elapsed => running ? now - _started! : 0;
  bool enabled(Setting key) => _options.contains(key);
  String at(int? time) => time == null ? '暂无记录' : hms(time);

  String get state {
    if (!paired) return '等待本机配对';
    if (!permitted) return '需要麦克风权限';
    if (!running) return endedBy == null ? '准备就绪' : '监测已停止';
    if (interrupted) return '采集已中断';
    if (full) return '存档写入失败';
    if (!hasInput) return '等待音频输入';
    if (!writing) return '等待写入';
    return offline ? '本地监测中' : '全天监测中';
  }

  String get guidance {
    if (!paired) return '请先在这部手机上确认配对。';
    if (endedBy == EndReason.permission && !permitted) {
      return '权限已撤销，监测已停止。授权后需手动开启。';
    }
    if (!permitted) return '拒绝授权不会开始采集，可在本机重新授权。';
    if (!running) {
      return switch (endedBy) {
        null => '请在本机主动开启监测。',
        EndReason.system => '${at(_ended)} 系统停止，重新打开后需手动开启。',
        EndReason.permission => '权限已恢复，请在本机重新开启。',
        EndReason.local => '${at(_ended)} 已停止，最后写入见本机状态。',
      };
    }
    if (interrupted) return '请检查其他应用是否占用麦克风，恢复后核对写入。';
    if (full) return '空间不足。采集仍可用，请腾出空间后重试写入。';
    if (!writing) return '请等到有输入且写入成功，再锁屏。';
    if (offline) return '主控暂时收不到实时声音，本机继续写入。';
    return '输入和写入均正常，可以锁屏。';
  }

  void confirmPairing() {
    if (locked || paired) return;
    paired = true;
    lastReport = now;
    notifyListeners();
  }

  void respondToPermission(bool allow) {
    if (locked || !paired || running) return;
    permitted = allow;
    notifyListeners();
  }

  void beginLocally() {
    if (!paired || !permitted || running || locked) return;
    _started = now;
    _waitingForWrite = true;
    endedBy = null;
    _firstFrame = null;
    interrupted = false;
    notifyListeners();
  }

  void advance(int seconds) {
    if (seconds <= 0) return;
    now += seconds;
    if (paired && !offline && now - lastReport! >= 15) lastReport = now;
    if (_ackAt != null && now >= _ackAt!) {
      receipt = locked && !offline
          ? LockReceipt.locked
          : LockReceipt.unavailable;
      _ackAt = null;
    }
    if (running && !interrupted) {
      if (_firstFrame == null || now - lastInput! >= 5) {
        _firstFrame ??= now;
        lastInput = now;
      }
      if (!full && now > _firstFrame! && (!writing || now - lastWrite! >= 10)) {
        lastWrite = now;
        _waitingForWrite = false;
      }
    }
    notifyListeners();
  }

  void setOffline(bool value) {
    if (!paired) return;
    offline = value;
    if (!value) lastReport = now;
    notifyListeners();
  }

  void setInterrupted(bool value) {
    if (!running) return;
    interrupted = value;
    _firstFrame = null;
    _waitingForWrite = true;
    notifyListeners();
  }

  void setFull(bool value) {
    if (!running) return;
    full = value;
    _waitingForWrite = true;
    notifyListeners();
  }

  void change(Setting setting, {required bool verified}) {
    if (locked || (protected && !verified)) return;
    if (!_options.remove(setting)) _options.add(setting);
    notifyListeners();
  }

  void lockLocally() {
    if (!paired) return;
    locked = true;
    receipt = LockReceipt.none;
    notifyListeners();
  }

  void requestRemoteLock() {
    _ackAt = null;
    if (!paired || offline) {
      receipt = LockReceipt.unavailable;
    } else if (!enabled(Setting.remoteLock)) {
      receipt = LockReceipt.rejected;
    } else {
      locked = true;
      receipt = LockReceipt.pending;
      _ackAt = now + 2;
    }
    notifyListeners();
  }

  void unlock({required bool verified}) {
    if (!verified) return;
    locked = false;
    _ackAt = null;
    receipt = LockReceipt.none;
    notifyListeners();
  }

  void stopLocally({required bool verified}) {
    if (!running || protected && !verified) return;
    if (writing) lastWrite = now;
    _stop(EndReason.local);
  }

  // 模拟操作系统的决定，应用内防误触不能阻止系统停止或撤权。
  void systemStop({bool revoke = false}) {
    if (revoke) permitted = false;
    _stop(revoke ? EndReason.permission : EndReason.system);
  }

  void _stop(EndReason reason) {
    _ended = now;
    endedBy = reason;
    _started = null;
    _firstFrame = null;
    interrupted = false;
    full = false;
    notifyListeners();
  }
}
