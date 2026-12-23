import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart' show sha256;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'shared_inputs.dart' show ask, Choices, field;
import 'live/client.dart';
import 'live/activity.dart';
import 'live/health.dart';
import 'live/listener.dart';
import 'link.dart' show openRtc;
import 'review.dart' show reviewRequests;
import 'live/sign_in.dart';
import 'live/monitor_panel.dart';
import 'live/publisher.dart';
import 'theme.dart';

part 'live/fleet.dart';
part 'live/fetched.dart';

void main() => runApp(const RoomGuardLive());

class RoomGuardLive extends StatefulWidget {
  const RoomGuardLive({super.key});
  @override
  State<RoomGuardLive> createState() => _RoomGuardLiveState();
}

class _RoomGuardLiveState extends State<RoomGuardLive> {
  bool dark = false;
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'RoomGuard',
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: roomTheme(false),
    darkTheme: roomTheme(true),
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    home: Home(() => setState(() => dark = !dark)),
  );
}

class Home extends StatefulWidget {
  const Home(this.toggle, {super.key});
  final VoidCallback toggle;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with WidgetsBindingObserver {
  RoomClient? api;
  Publisher? publisher;
  MobileListener? listener;
  final commands = DeviceCommands();
  String? shareSession;
  bool lockChecked = false;
  bool alertSyncError = false;
  int pendingEvents = 0;
  String get platform => api?.platform == 'ios' ? 'iOS' : 'Android';
  bool get local => status['kind'] == 'local';
  bool get locked => status['locked'] == true;
  bool get protected => status['protected'] == true;
  bool disposing = false;
  Json? fleet;
  final exchanges = <String, Json>{};
  final playbackLease = PlaybackLease();
  bool enrolled = false, eraseAllowed = false;
  bool needsProof = false;
  static const fixedHost = String.fromEnvironment('ROOMGUARD_ORIGIN');
  final indexed = <String, String>{};
  bool get managed => profile?['fleet'] == true;
  bool get chief => device?['role'] == 'controller';
  bool get viewer => chief || device?['role'] == 'listener';
  Json? profile;
  Json? device;
  Json status = {};
  List<Json> devices = [];
  final reminders = StationReminders();
  List events = [];
  final name = TextEditingController(text: '主卧备用机');
  final old = TextEditingController(), next = TextEditingController();
  String role = 'monitor', note = '';
  int tab = 0;
  bool busy = false, confirmed = false;
  bool allowRefresh = false;
  Completer<void>? reading;
  Completer<void>? refreshing;
  bool get checking => refreshing != null;
  late Timer ticker;
  int elapsed = 0;
  bool get active => status['active'] == true;
  Json get detachedStatus => {
    'active': active,
    'mine': false,
    'stopProtected': status['stopProtected'] == true || protected,
  };
  Json get scope => {
    'origin': device?['archive_origin'] ?? api!.origin,
    'account': api!.account,
    'device': device?['device_id'],
    'role': device?['role'],
    'role_version': device?['role_version'],
  };
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(poll());
    ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(poll());
      if (++elapsed % 15 == 0) unawaited(refresh());
      if (exchanges.values.any(
        (job) =>
            job['purpose'] == 'history' &&
            DateTime.now().millisecondsSinceEpoch >= job['expires_ms'],
      )) {
        unawaited(stopFetched());
      }
    });
  }

  Future<void> poll() async {
    final previous = reading;
    if (previous != null) await previous.future;
    if (!mounted || disposing) return;
    if (reading != null) return reading!.future;
    final pending = reading = Completer<void>();
    final client = api;
    final id = device?['device_id'];
    try {
      final updated = await bridge.invokeMapMethod<String, dynamic>(
        'status',
        api == null ? null : scope,
      );
      if (mounted &&
          updated != null &&
          client == api &&
          id == device?['device_id']) {
        if (updated['active'] != true ||
            updated['mine'] != true ||
            updated['session'] != status['session'] ||
            updated['stopping'] == true) {
          closeTransfer();
        }
        if (playbackLease.clip != null &&
            status['playing'] == playbackLease.clip &&
            updated['playing'] != playbackLease.clip) {
          playbackLease.cancel();
        }
        listener?.observe(updated);
        if (updated['locked'] == true && !locked) {
          unawaited(endListening());
          Navigator.of(context).popUntil((route) => route.isFirst);
          tab = 0;
          old.clear();
          next.clear();
        }
        setState(() {
          status = updated;
          lockChecked =
              updated.containsKey('capture') || updated['mine'] == false;
        });
      }
    } on PlatformException {
      if (mounted && client == api && id == device?['device_id']) {
        setState(() {
          status = {
            ...detachedStatus,
            'locked': locked,
            'protected': protected,
          };
          lockChecked = false;
          note = '本机状态未知，请核对系统前台通知。';
        });
      }
    } finally {
      reading = null;
      pending.complete();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && playbackLease.clip != null) {
      unawaited(stopFetched());
    }
    if (state == AppLifecycleState.resumed) {
      unawaited(poll());
      unawaited(refresh());
    } else if (state == AppLifecycleState.paused && listener != null) {
      unawaited(endListening());
      note = '应用进入后台，已结束本端收听。';
    }
  }

  @override
  void dispose() {
    disposing = true;
    unawaited(endListening());
    closeTransfer();
    WidgetsBinding.instance.removeObserver(this);
    ticker.cancel();
    playbackLease.cancel();
    api?.close();
    name.dispose();
    old.dispose();
    next.dispose();
    super.dispose();
  }

  void leave() {
    resetDevice();
    if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
    api?.close();
    api = null;
    profile = null;
    device = null;
    old.clear();
    next.clear();
    name.text = '主卧备用机';
    tab = 0;
    role = 'monitor';
    events = [];
    devices = [];
    confirmed = false;
    status = detachedStatus;
    unawaited(bridge.invokeMethod<void>('stopPlayback'));
  }

  Future<void> handle(Object error) async {
    if (error is ApiError) {
      note = error.message;
      if (error.expired) {
        leave();
      } else if (error.code == 'proof_required') {
        needsProof = true;
      } else if (error.code == 'device_not_found' && api != null) {
        resetDevice();
        if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
        confirmed = false;
        unawaited(bridge.invokeMethod<void>('stopPlayback'));
        device = null;
        status = detachedStatus;
        await bridge.invokeMethod<void>('forget', scope);
        await poll();
        note = '配对已失效，已关闭在线传输和原配对的录音访问。';
      } else if (error.code == 'network' ||
          error.code == 'role_changed' ||
          error.code == 'tls') {
        confirmed = false;
        devices = [];
      }
    } else if (error is PlatformException) {
      note = error.message ?? '本机操作失败，请核对系统权限与存储。';
    } else {
      note = '未能确认操作结果，请刷新并核对。';
    }
  }

  Future<void> perform(Future<void> Function() action) async {
    if (busy) return;
    final pending = refreshing;
    final client = api;
    final id = device?['device_id'];
    final version = device?['role_version'];
    setState(() {
      busy = true;
      note = '';
    });
    try {
      if (pending != null) {
        final beforeLock = locked;
        await pending.future;
        if (!mounted ||
            client != api ||
            (!beforeLock && locked) ||
            (id != null && !lockChecked)) {
          return;
        }
        if (id != device?['device_id'] || version != device?['role_version']) {
          note = '配对或角色已变化，请核对当前设备再操作。';
          return;
        }
      }
      await action();
    } catch (e) {
      await handle(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> verify() async {
    final bound = device!;
    final updated = await api!.verify(bound);
    if (updated['device_id'] != bound['device_id']) {
      throw ApiError('role_changed', '请在本机核对配对和角色。');
    }
    if (updated['role_version'] != bound['role_version']) {
      commands.clear();
      reminders.clear();
      resetErase();
      playbackLease.cancel();
      exchanges.clear();
      if (bound['role_version'] != null) {
        await bridge.invokeMethod<void>('stopPlayback');
      }
      if (bound['role_version'] != null && mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    }
    if (updated['role_version'] != bound['role_version'] ||
        updated['role'] != 'monitor') {
      closeTransfer();
    }
    if (!const {'controller', 'listener'}.contains(updated['role']) ||
        updated['role_version'] != bound['role_version']) {
      await endListening();
    }
    device = {...bound, ...updated};
    confirmed = true;
  }

  Future<void> sync() async {
    final client = api!;
    profile = await client.me();
    if (device == null) {
      final entry = await bridge.invokeMethod<String>('binding', scope);
      if (entry != null) device = jsonDecode(entry) as Json;
    }
    if (managed && !enrolled) await enroll();
    if (device != null) {
      await verify();
      await poll();
      if (managed) await fleetState();
      if (device!['role'] == 'monitor' && status['capture'] != null) {
        final bound = device!;
        final receipt = await client.report(
          bound,
          bound['last_sequence'] + 1,
          monitorReport(
            status,
            publisher?.transmission ?? 'local_only',
            shareSession != null && shareSession == status['session'],
          ),
        );
        await commands.apply(
          client,
          bound,
          receipt['commands'] ?? [],
          executeCommand,
        );
        if (status.containsKey('soundAlert')) await syncAlerts(client, bound);
      }
    }
    if (viewer || device == null) {
      devices = await client.devices();
      if (device?['role'] == 'controller' && !locked && lockChecked) {
        unawaited(
          reminders.refresh(client, devices).then((_) {
            if (mounted && !disposing && api == client) setState(() {});
          }),
        );
      }
    }
    if (tab == 1) events = await client.events();
    if (managed && confirmed && !locked && !allowRefresh) {
      await reconcileErases();
    }
    if (managed &&
        confirmed &&
        !locked &&
        !allowRefresh &&
        device?['role'] == 'monitor') {
      await syncIndex();
    }
  }

  Future<void> refresh() async {
    if (checking || (busy && !allowRefresh) || api == null) return;
    final pending = refreshing = Completer<void>();
    try {
      await sync();
    } catch (e) {
      confirmed = false;
      devices = [];
      await stopFetched();
      await handle(e);
    } finally {
      refreshing = null;
      pending.complete();
      if (mounted) setState(() {});
    }
  }

  // 保持前台操作互斥。等待决定时让心跳继续，执行前等待正在进行的核验。
  Future<bool> waitForUser(Future<bool> Function() decide) async {
    if (!busy || device?['role'] != 'monitor') return decide();
    final client = api;
    final id = device!['device_id'];
    final version = device!['role_version'];
    final wasLocked = locked;
    final wasActive = active;
    final session = status['session'];
    allowRefresh = true;
    bool accepted;
    try {
      accepted = await decide();
    } finally {
      allowRefresh = false;
      await refreshing?.future;
    }
    if (!accepted || !mounted || disposing) return false;
    // 停录后的快照仍带旧会话编号，确认生效前还要核对当前运行状态。
    await poll();
    if (!mounted || disposing) return false;
    if (client != api ||
        id != device?['device_id'] ||
        version != device?['role_version'] ||
        !lockChecked ||
        wasLocked != locked ||
        wasActive != active ||
        status['stopping'] == true ||
        session != status['session']) {
      note = '设备或监测状态已变化，请重新核对后操作。';
      return false;
    }
    return true;
  }

  Future<bool> confirm(String title, String text, String button) =>
      waitForUser(() => ask(context, title, text, button));

  Future<void> review() async {
    await verify();
    if (!mounted || !lockChecked || locked || device?['role'] != 'monitor') {
      return;
    }
    final client = api!;
    final bound = device!;
    final original = scope;
    bool current() =>
        mounted &&
        !disposing &&
        api == client &&
        client.account == original['account'] &&
        device?['device_id'] == original['device'] &&
        device?['role'] == 'monitor' &&
        device?['role_version'] == original['role_version'] &&
        confirmed &&
        lockChecked &&
        !locked;
    // 取件只读原配对快照。保留前台操作互斥，心跳与命令仍由唯一的刷新任务执行。
    allowRefresh = true;
    try {
      await reviewRequests(context, client, bound, original, current);
    } catch (_) {
      // 先等并发刷新完成撤权或换角，避免迟到错误再次清除当前配对。
      allowRefresh = false;
      await refreshing?.future;
      if (current()) rethrow;
    } finally {
      allowRefresh = false;
    }
  }

  Future<void> pair() async {
    final client = api!;
    final offer = await client.offer(name.text.trim(), role);
    if (!mounted) return;
    final accepted = await ask(
      context,
      '在这部手机上确认？',
      '${profile!["address"]}\n${offer["name"]} · $platform · ${role == "monitor" ? "监测端" : "主控"}\n\n请仅配对本人持有或获授权的设备，5 分钟内确认。本次不会开启麦克风。',
      '确认配对',
    );
    if (!accepted) return;
    final created = await client.confirm(offer);
    final saved = {
      'device_id': created['device_id'],
      'device_key': created['device_key'],
    };
    try {
      await bridge.invokeMethod<void>('remember', {
        ...scope,
        'binding': jsonEncode(saved),
      });
    } catch (_) {
      throw ApiError('vault', '已配对但未能安全保存本机凭据，请在主控解绑后重新配对。');
    }
    device = saved;
    status = detachedStatus;
    note = '配对已确认。';
    await sync();
  }

  Future<void> changeDevice({required bool remove}) async {
    await poll();
    if (!mounted || !lockChecked || locked) return;
    final version = device!['role_version'];
    final toController = device!['role'] == 'monitor';
    final title = remove
        ? '解除配对'
        : toController
        ? '切换到主控'
        : '切换到监测端';
    final recording = active && status['mine'] == true;
    final running = recording || listener?.enabled == true;
    if (!await confirm(
      '$title？',
      '${device!["name"]}\n${running ? "先停止本机录音和收听，封存已写入的声音。取消可保留任务。" : ""}${remove ? "解绑后本机文件保留，原配对的回放入口将不再可用。" : "切换后不会自动开麦。"}',
      running ? '停止并继续' : '确认',
    )) {
      return;
    }
    if (protected && !await authenticate(title)) return;
    await verify();
    if (device!['role_version'] != version) {
      throw ApiError('role_changed', '角色已变化，请刷新。');
    }
    if (recording) await stop();
    await endListening();
    resetDevice();
    await bridge.invokeMethod<void>('stopPlayback');
    if (remove) {
      await api!.unbind(device!);
      if (device?['archive_origin'] != null) {
        await bridge.invokeMethod<void>('forget', {
          ...scope,
          'origin': api!.origin,
        });
      }
      await bridge.invokeMethod<void>('forget', scope);
      confirmed = false;
      device = null;
      status = detachedStatus;
      note = '已解除配对。';
    } else {
      final updated = await api!.switchRole(
        device!,
        toController ? 'controller' : 'monitor',
      );
      device = {...device!, ...updated};
      note = '已切换角色。';
    }
    await sync();
  }

  Future<void> stop() async {
    closeTransfer();
    await bridge.invokeMethod<void>('stop', {
      if (api != null) ...scope,
      'session': status['session'],
    });
    await poll();
    if (active) throw ApiError('stopping', '仍在封存，请稍后核对。');
  }

  void closeTransfer({bool revoke = true}) {
    if (revoke) shareSession = null;
    final old = publisher;
    publisher = null;
    old?.stop();
  }

  Future<void> share() async {
    final session = status['session'];
    final version = device!['role_version'];
    if (protected && !await authenticate('允许在线收听')) return;
    if (!mounted ||
        !await confirm(
          '允许本次在线收听？',
          '本次通过${api!.rtc == null ? "私网服务 ${api!.origin}" : "WebRTC 加密通道（可经中继）"}传送实时音频。主控及获准监听端可收听，主控可保存、另授保存权限及请求暂停或恢复传输。不发送历史文件。在本机关闭后需重新授权。',
          '允许本次传输',
        )) {
      return;
    }
    await verify();
    await poll();
    if (!mounted ||
        !active ||
        status['mine'] != true ||
        status['session'] != session ||
        session == null ||
        status['capture'] != 'capturing' ||
        device!['role'] != 'monitor' ||
        device!['role_version'] != version) {
      throw ApiError('ended', '当前监测已变化，请核对后再授权。');
    }
    shareSession = session;
    publish(session);
    elapsed = 13;
  }

  void publish(String session) {
    final args = {...scope, 'session': session};
    final transfer = Publisher(
      api!,
      device!,
      () => bridge.invokeMethod<Uint8List>('mediaRead', args),
      () => bridge.invokeMethod<void>('mediaDetach', args),
      () {
        if (mounted && !disposing) setState(() {});
      },
    );
    publisher = transfer;
    unawaited(transfer.run());
  }

  Future<void> stopButton() async {
    try {
      if ((protected || status['stopProtected'] == true) &&
          !await verifyIdentity('停止本机录音')) {
        return;
      }
      await stop();
      if (mounted) {
        setState(
          () => note = device == null ? '本机录音已停止。' : '本机已停止，请在录音中核对封存结果。',
        );
      }
      if (!busy && !checking && api != null) await refresh();
    } catch (e) {
      if (mounted) setState(() => note = '请核对停止和封存结果，必要时从系统停止。');
    }
  }

  Future<void> start() async {
    final only = device!['role'] == 'controller';
    if (!lockChecked || locked || active || (!only && !confirmed)) return;
    if (!await confirm(
      only ? '仅录这部手机的声音？' : '开启全天监测？',
      '${only ? "使用主控本机麦克风，与在线保存分开。收听时建议佩戴耳机，防止回录。\n" : ""}仅在本人持有或已获授权的设备上使用，并遵守所在地录音要求。声音加密保存在这部手机。系统保留麦克风指示和停止入口。',
      '在本机开启',
    )) {
      return;
    }
    final before = device!['role_version'];
    if (!only) await verify();
    if (!mounted ||
        device!['role'] != (only ? 'controller' : 'monitor') ||
        before != device!['role_version']) {
      throw ApiError('role_changed', '角色已变化，请刷新。');
    }
    await bridge.invokeMethod<void>('start', {
      ...scope,
      'kind': only ? 'local' : 'monitor',
    });
    await poll();
    note = '启动请求已提交，请等到采集和写入均正常再锁屏。';
    elapsed = 13;
  }

  void resetDevice() {
    playbackLease.cancel();
    exchanges.clear();
    resetErase();
    needsProof = false;
    fleet = null;
    enrolled = false;
    closeTransfer();
    commands.clear();
    reminders.clear();
    unawaited(endListening());
    api?.rtc = null;
    pendingEvents = 0;
    alertSyncError = false;
    lockChecked = false;
  }

  Future<void> syncAlerts(RoomClient client, Json bound) async {
    try {
      final args = scope;
      final items =
          await bridge.invokeListMethod<dynamic>('events', args) ?? [];
      pendingEvents = items.length;
      if (items.isNotEmpty) {
        final result = await client.mediaRequest(
          'devices/${bound["device_id"]}/events',
          {
            ...proof(bound),
            'events': [
              for (final event in items)
                {
                  'id': event['id'],
                  'at': observed(event['at']),
                  'kind': event['kind'],
                  'confidence': event['confidence'],
                },
            ],
          },
        );
        final ids = (result['accepted'] as List)
            .where((id) => items.any((e) => e['id'] == id))
            .toList();
        await bridge.invokeMethod<void>('eventsAck', {...args, 'ids': ids});
        pendingEvents -= ids.length;
      }
      alertSyncError = false;
    } catch (e) {
      alertSyncError = true;
      if (e is ApiError && (e.expired || e.code == 'device_not_found')) rethrow;
    }
  }

  Future<String?> executeCommand(
    String kind,
    String? session,
    DateTime deadline,
  ) async {
    if (!mounted || disposing || api == null || device?['role'] != 'monitor') {
      return 'inactive';
    }
    if (kind == 'query') return null;
    final args = {
      ...scope,
      'session': session,
      'remote': true,
      'expires': deadline.millisecondsSinceEpoch,
    };
    final current = await bridge.invokeMapMethod<String, dynamic>(
      'status',
      scope,
    );
    if (!mounted ||
        disposing ||
        session == null ||
        current == null ||
        current['session'] != session ||
        current['active'] != true ||
        current['mine'] != true ||
        current['kind'] == 'local' ||
        current['stopping'] == true) {
      return 'inactive';
    }
    if (!deadline.isAfter(DateTime.now())) return 'expired';
    switch (kind) {
      case 'stop':
        closeTransfer();
        await bridge.invokeMethod<void>('stop', args);
        await poll();
        return active ? 'error' : null;
      case 'local_only':
        closeTransfer(revoke: false);
        return null;
      case 'lock':
        if (current['lockAllowed'] != true) return 'denied';
        await bridge.invokeMethod<void>('options', {...args, 'locked': true});
        await poll();
        return locked ? null : 'error';
      case 'resume':
      case 'recover':
        if (current['capture'] != 'capturing' || session != shareSession) {
          return 'denied';
        }
        if (kind == 'recover' &&
            const ['failed', 'storage_full'].contains(current['writing'])) {
          await bridge.invokeMethod<void>('recover', args);
          for (int i = 0; i < 16; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
            await poll();
            if (!mounted ||
                !active ||
                status['session'] != session ||
                session != shareSession) {
              return 'inactive';
            }
            if (status['writing'] == 'writing') break;
          }
          if (status['writing'] != 'writing') return 'error';
        }
        if (!deadline.isAfter(DateTime.now())) return 'expired';
        if (publisher?.connected != true) {
          closeTransfer(revoke: false);
          publish(session);
          final currentPublisher = publisher!;
          for (
            int i = 0;
            i < 32 &&
                currentPublisher.enabled &&
                !currentPublisher.connected &&
                deadline.isAfter(DateTime.now());
            i++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          if (!currentPublisher.connected ||
              !deadline.isAfter(DateTime.now())) {
            if (publisher == currentPublisher) closeTransfer(revoke: false);
            return deadline.isAfter(DateTime.now()) ? 'error' : 'expired';
          }
        }
        return null;
      default:
        return 'unsupported';
    }
  }

  Future<bool> authenticate(String reason) =>
      waitForUser(() => verifyIdentity(reason));

  Future<bool> verifyIdentity(String reason) async {
    final ok = await bridge.invokeMethod<bool>('authenticate', {
      if (api != null) ...scope,
      'reason': reason,
    });
    if (ok != true && mounted) setState(() => note = '未通过本机身份验证，操作已取消。');
    return ok == true && mounted;
  }

  Future<void> option(String key, bool value) async {
    if (key == 'lockAllowed' && value) {
      if (!await confirm(
        '允许主控请求锁定？',
        '有效监测期间允许本人已配对主控请求锁定管理页。本机验证后可解锁，停止和系统撤权始终可用。',
        '允许',
      )) {
        return;
      }
    }
    if ((protected || ['protected', 'locked', 'lockAllowed'].contains(key)) &&
        !await authenticate('更改本机保护设置')) {
      return;
    }
    await bridge.invokeMethod<void>('options', {...scope, key: value});
    await poll();
    elapsed = 13;
  }

  Future<void> endListening() async {
    final current = listener;
    listener = null;
    await current?.stop();
    if (current != null && mounted && !disposing) {
      setState(() {
        if (current.warning.isNotEmpty) note = current.warning;
      });
    }
  }

  Future<void> listen(Json row) async {
    playbackLease.cancel();
    await bridge.invokeMethod<void>('stopPlayback');
    if (!mounted) return;
    if (listener?.enabled == true &&
        !await ask(
          context,
          '切换音源？',
          '从 ${listener!.device["name"]} 切到 ${row["name"]}。先封存当前副本，切换后在线保存默认关闭。',
          '确认切换',
        )) {
      return;
    }
    await verify();
    if (!mounted || !viewer) return;
    await endListening();
    if (!mounted) return;
    final current = MobileListener(api!, row, scope, () {
      if (mounted && !disposing) setState(() {});
    });
    listener = current;
    unawaited(current.run());
  }

  void openReport(Json row) {
    if (!lockChecked || locked || !confirmed || device == null) return;
    final page = ActivityLog(
      api!,
      row,
      controller: device?['role'] == 'controller',
      binding: device!,
      stop: active ? stopButton : null,
    );
    unawaited(
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page)),
    );
  }

  void playbackExpired() {
    unawaited(stopFetched());
    if (mounted && !disposing) setState(() => note = '取件授权失效或连接中断，已停止回听。');
  }

  Future<void> openArchive(String kind, [Json? source]) async {
    if (playbackLease.clip != null) await stopFetched();
    if (!mounted) return;
    if (listener?.enabled == true) {
      if (!await ask(context, '结束收听，打开录音库？', '当前收听会结束，副本将封存。', '结束并打开')) return;
      await endListening();
    }
    await verify();
    if (!mounted || locked) return;
    final library = Archive(
      scope,
      api!,
      device!,
      active,
      stopButton,
      kind: kind,
      source: source,
      protected: protected,
    );
    unawaited(
      Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => library)),
    );
  }

  Widget settings(bool monitor) => ExpansionTile(
    title: const Text('声音与操作保护'),
    children: [
      for (final (key, title, caption) in [
        if (monitor) ('soundAlert', '声音告警', '本机粗筛高音量、撞击、疑似玻璃破碎和持续噪声。仅同步事件信息。'),
        ('quiet', '低干扰', '减少应用提示，保留必要的系统指示与停止入口。'),
        ('protected', '防误触', '停止本机录音、解绑、切换角色和重要设置需验证。'),
        if (monitor) ('lockAllowed', '允许主控请求锁定', '仅在本机同意后生效，锁定不改变采集。'),
      ])
        SwitchListTile(
          value: status[key] == true,
          onChanged: (v) => perform(() => option(key, v)),
          title: Text(title),
          subtitle: Text(caption),
          contentPadding: EdgeInsets.zero,
        ),
      TextButton.icon(
        onPressed: () => perform(() => option('locked', true)),
        icon: const Icon(Icons.lock_outline),
        label: const Text('锁定管理页'),
      ),
    ],
  );

  Widget transport() => fleet?['public'] == true
      ? const Text('WebRTC · 加密直连或中继，断网仍在本机保存录音')
      : SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('WebRTC 直连'),
          subtitle: Text(api!.rtc == null ? '当前使用私网转发' : '两端都需选择直连'),
          value: api!.rtc != null,
          onChanged: listener?.enabled == true || shareSession != null
              ? null
              : (v) => perform(() async {
                  if (protected && !await authenticate('更改传输方式')) return;
                  api!.rtc = v ? openRtc : null;
                }),
        );

  Widget controller() {
    final playback = listener;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (active && status['mine'] == true)
          MonitorPanel(status)
        else if (!active && chief)
          ActionButton('仅录音', Icons.mic_none_rounded, () => perform(start)),
        if (confirmed && chief)
          TextButton(
            onPressed: () => perform(() => openArchive('local')),
            child: const Text('主控本机录音'),
          ),
        transport(),
        if (playback != null) ...[
          Surface(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  playback.device['name'],
                  style: type(17, context.ink, FontWeight.w700),
                ),
                Text(playback.message, style: type(15, context.green)),
                Text(
                  '最后收帧  ${stamp(playback.received?.millisecondsSinceEpoch)}\n播放器处理  ${stamp(playback.processed?.millisecondsSinceEpoch)}',
                  style: type(13, context.sub),
                ),
                if (playback.warning.isNotEmpty)
                  Text(playback.warning, style: type(13, context.amber)),
                if (playback.ready &&
                    playback.canSave &&
                    hasRight(playback.device, 'save'))
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('在线保存录音到本地'),
                    subtitle: const Text('只保存本端实际收到的远端声音'),
                    value: playback.saving,
                    onChanged: (v) => perform(() => playback.toggleSave(v)),
                  ),
                TextButton(
                  onPressed: endListening,
                  child: Text(playback.enabled ? '结束收听' : '关闭提示'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (!devices.any((row) => row['role'] == 'monitor'))
          const Text('暂无可核对的监测端。请检查网络、配对与角色。'),
        if (chief && devices.any((row) => row['role'] == 'monitor'))
          Text('站内提醒 · 前台约每 15 秒更新，详情见报告与控制。', style: type(13, context.sub)),
        for (final row in devices.where((r) => r['role'] == 'monitor'))
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Surface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '${row["name"]} · ${row["platform"]} · ${connection(row["connection"])}',
                    style: type(16, context.ink, FontWeight.w600),
                  ),
                  Text(
                    '最近连接  ${stamp(row["last_connected_at"])}\n最后报告  ${stamp(row["last_report_at"])}\n最近异常  ${issue(row["last_issue"])} ${stamp(row["last_issue_at"])}',
                    style: type(14, context.sub),
                  ),
                  if (row['connection'] == 'lost')
                    Text('当前情况未知，请在原机检查网络和供电。', style: type(14, context.amber)),
                  if (reminders.latest[row['device_id']] case final event?)
                    Text(
                      '最近提醒 · ${eventTitle(event["kind"])}\n${stamp(event["at"])}',
                      style: type(14, context.amber),
                    ),
                  if (reminders.unavailable.contains(row['device_id']))
                    Text('站内提醒暂不可用，请刷新。', style: type(14, context.amber)),
                  if (managed) ...fetchControls(row),
                  Wrap(
                    children: [
                      if (playback?.enabled != true ||
                          playback!.device['device_id'] != row['device_id'])
                        TextButton(
                          onPressed: () => perform(() => listen(row)),
                          child: Text(
                            playback?.enabled == true ? '切换收听' : '收听',
                          ),
                        ),
                      if (chief)
                        TextButton(
                          onPressed: () => openReport(row),
                          child: const Text('报告与控制'),
                        ),
                      if (chief)
                        TextButton(
                          onPressed: () =>
                              perform(() => openArchive('copy', row)),
                          child: const Text('实收副本'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget manage() {
    if (managed && (device == null || fleet == null)) {
      return Column(
        children: [
          const Text('设备登记尚未确认，请刷新重试。'),
          if (needsProof && device == null && fixedHost.isNotEmpty)
            TextButton(
              onPressed: () => perform(restoreArchive),
              child: const Text('固定地址已更换，核对旧设备和本机录音'),
            ),
        ],
      );
    }
    if (device == null) {
      return Surface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('配对这部手机', style: type(22, context.ink, FontWeight.w700)),
            const SizedBox(height: 16),
            field('设备名称', name, limit: 64),
            const SizedBox(height: 14),
            Choices(
              const ['监测端', '主控'],
              role == 'monitor' ? 0 : 1,
              (i) => setState(() => role = i == 0 ? 'monitor' : 'controller'),
            ),
            const SizedBox(height: 12),
            Text('在本机选择用途并核对，麦克风需另行授权。', style: type(14, context.sub)),
            const SizedBox(height: 18),
            ActionButton(
              '申请本机配对',
              Icons.phone_android_rounded,
              () => perform(pair),
            ),
          ],
        ),
      );
    }
    final monitor = device!['role'] == 'monitor';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          device!['name'] ?? '核对设备中',
          style: type(22, context.ink, FontWeight.w700),
        ),
        Text(
          confirmed
              ? '$platform · 本机${roleName(device!["role"])} · 已登记'
              : '配对状态待核对，请刷新。',
          style: type(14, context.sub),
        ),
        const SizedBox(height: 16),
        if (managed && confirmed) ...fleetControls(),
        if (monitor) ...[
          MonitorPanel(status),
          transport(),
          if (active &&
              status['mine'] == true &&
              status['session'] != null) ...[
            const SizedBox(height: 12),
            Text(
              publisher?.state ??
                  (shareSession == null
                      ? '仅本机保存 · 在线传输未开启'
                      : '已暂停传输 · 主控可请求恢复'),
              style: type(14, context.sub),
            ),
            if (shareSession != null)
              TextButton(
                onPressed: () => perform(() async {
                  if (protected && !await authenticate('关闭在线传输')) return;
                  closeTransfer();
                  elapsed = 13;
                }),
                child: const Text('关闭在线传输'),
              )
            else if (confirmed && status['capture'] == 'capturing')
              TextButton(
                onPressed: () => perform(share),
                child: const Text('允许在线收听'),
              ),
          ],
          if (!active && confirmed) ...[
            const SizedBox(height: 12),
            ActionButton(
              '开启全天监测',
              Icons.mic_none_rounded,
              () => perform(start),
            ),
          ],
          if (confirmed) ...[
            TextButton.icon(
              onPressed: () => perform(() => openArchive('monitor')),
              icon: const Icon(Icons.library_music_outlined),
              label: const Text('本机录音'),
            ),
            Wrap(
              alignment: WrapAlignment.center,
              children: [
                TextButton(
                  onPressed: () => openReport(device!),
                  child: const Text('运行报告'),
                ),
                TextButton(
                  onPressed: () => perform(review),
                  child: Text(managed ? '核对取件申请' : '主控取件申请'),
                ),
              ],
            ),
          ],
          if (alertSyncError || pendingEvents > 0)
            Text('声音事件待同步。请检查网络和本机存储。', style: type(14, context.amber)),
        ] else if (viewer)
          controller(),
        if (monitor || chief) settings(monitor),
        const SizedBox(height: 12),
        if (confirmed && !managed) ...[
          ActionButton(
            monitor ? '切换到主控' : '切换到监测端',
            Icons.swap_horiz_rounded,
            () => perform(() => changeDevice(remove: false)),
            secondary: true,
          ),
          TextButton(
            onPressed: () => perform(() => changeDevice(remove: true)),
            child: Text('解除配对', style: type(15, context.danger)),
          ),
        ],
      ],
    );
  }

  Widget security() => Surface(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('修改密码', style: type(18, context.ink, FontWeight.w600)),
        const SizedBox(height: 16),
        field('当前密码', old, secret: true),
        const SizedBox(height: 16),
        field('新密码', next, secret: true, hint: '15 至 128 个字符'),
        const SizedBox(height: 12),
        ActionButton(
          '保存新密码',
          Icons.check_rounded,
          () => perform(() async {
            if (protected && !await authenticate('修改密码')) return;
            await api!.change(old.text, next.text);
            enrolled = false;
            old.clear();
            next.clear();
            note = '密码已更新，其他端需重新登录。';
            await sync();
          }),
        ),
        const SizedBox(height: 16),
        Text('最近安全记录', style: type(17, context.ink, FontWeight.w600)),
        for (final event in events.take(6))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '${issue(event["kind"])} · ${stamp(event["happened_at"])}',
              style: type(13, context.sub),
            ),
          ),
        const SizedBox(height: 16),
        ActionButton(
          '退出全部会话',
          Icons.logout_rounded,
          () => perform(() async {
            if (await confirm(
              '退出全部会话？',
              '所有端均需重登。已开启的本机录音可以用底部或通知中的停止按钮结束。',
              '确认退出',
            )) {
              if (protected && !await authenticate('退出全部会话')) return;
              await api!.logout();
              leave();
              note = '已退出全部会话。';
            }
          }),
          stop: true,
        ),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 6, 4),
            child: Row(
              children: [
                CustomPaint(
                  size: const Size(29, 31),
                  painter: Logo(context.green),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'RoomGuard',
                    style: type(18, context.ink, FontWeight.w700),
                  ),
                ),
                if (api != null)
                  IconButton(
                    tooltip: '刷新',
                    onPressed: busy ? null : () => perform(sync),
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                IconButton(
                  tooltip: '切换主题',
                  onPressed: widget.toggle,
                  icon: Icon(
                    context.dark
                        ? Icons.light_mode_outlined
                        : Icons.dark_mode_outlined,
                  ),
                ),
              ],
            ),
          ),
          if (busy) const LinearProgressIndicator(),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Expanded(child: Text(note, style: type(14, context.amber))),
                  IconButton(
                    tooltip: '关闭提示',
                    onPressed: () => setState(() => note = ''),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
              child: api == null
                  ? SignIn((client, user) {
                      api = client;
                      profile = user;
                      unawaited(perform(sync));
                    })
                  : device != null && !lockChecked
                  ? const Center(child: Text('正在核对本机保护状态…'))
                  : locked
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '管理页已锁定',
                          style: type(22, context.ink, FontWeight.w700),
                        ),
                        const SizedBox(height: 16),
                        MonitorPanel(status),
                        const SizedBox(height: 16),
                        ActionButton(
                          '验证并解锁',
                          Icons.lock_open_rounded,
                          () => perform(() => option('locked', false)),
                        ),
                        const Text('锁定不改变麦克风状态。系统停止和撤权入口始终可用。'),
                      ],
                    )
                  : IgnorePointer(
                      ignoring: busy,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            '${profile!["address"]} · ${api!.origin}',
                            style: type(13, context.sub),
                          ),
                          const SizedBox(height: 12),
                          Choices(const ['设备管理', '账号安全'], tab, (i) {
                            if (i == tab) return;
                            setState(() {
                              tab = i;
                              old.clear();
                              next.clear();
                            });
                            if (i == 1) unawaited(perform(sync));
                          }),
                          const SizedBox(height: 16),
                          if (tab == 0) manage() else security(),
                        ],
                      ),
                    ),
            ),
          ),
          if (active && status['mine'] != true)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Text('这部手机仍有本机录音任务。可在此停止，开启防误触时须验证本机身份。'),
            ),
          if (active)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: ActionButton(
                local || status['mine'] != true ? '停止本机录音' : '停止本机监测',
                Icons.stop_rounded,
                stopButton,
                stop: true,
              ),
            ),
        ],
      ),
    ),
  );
}
