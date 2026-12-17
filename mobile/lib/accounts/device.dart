import 'package:material_ui/material_ui.dart';

import '../dashboard.dart';
import '../monitor.dart';
import '../theme.dart';
import 'forms.dart';
import 'preview.dart';

Future<bool> ask(
  BuildContext context,
  String title,
  String text,
  String confirm,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirm),
          ),
        ],
      ),
    ) ??
    false;

class PairHere extends StatefulWidget {
  const PairHere(this.api, this.submit, {super.key});
  final AccountPreview api;
  final Submit submit;
  @override
  State<PairHere> createState() => _PairHereState();
}

class _PairHereState extends State<PairHere> {
  final name = TextEditingController(text: '主卧备用机');
  Role role = Role.monitor;
  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  Future<void> request() async {
    FocusManager.instance.primaryFocus?.unfocus();
    Offer? pending;
    widget.submit(() {
      pending = widget.api.request(name.text, role);
      return '';
    });
    final offer = pending;
    if (offer == null) return;
    final deadline = offer.expires.toLocal().toString().substring(11, 19);
    final ok = await ask(
      context,
      '在这部手机上确认？',
      '${widget.api.label}\n${offer.name} · Android · ${role.label}\n\n只配对自己持有或已获授权的设备。请在 $deadline 前确认。此操作不会开启麦克风。',
      '确认配对',
    );
    if (!mounted) return;
    widget.submit(() {
      if (!ok) {
        widget.api.cancelOffer();
        return '已取消，未配对。';
      }
      widget.api.confirmHere(offer);
      return '已完成本机配对，麦克风未开启。';
    });
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('配对这部手机', style: type(23, context.ink, FontWeight.w700)),
      const SizedBox(height: 8),
      Text('在本机选择用途并确认，麦克风需另行授权。', style: type(14, context.sub)),
      const SizedBox(height: 18),
      Surface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            field('设备名称', name, limit: 64),
            const SizedBox(height: 18),
            Choices(
              const ['监测端', '主控'],
              role.index,
              (i) => setState(() => role = Role.values[i]),
            ),
            const SizedBox(height: 12),
            Text(
              role == Role.monitor ? '留在房间，手动开启本机监测。' : '随身使用，查看已配对的设备。',
              style: type(14, context.sub),
            ),
            const SizedBox(height: 22),
            ActionButton('申请本机配对', Icons.phone_android_rounded, request),
          ],
        ),
      ),
      const SizedBox(height: 16),
      Text('演示数据仅在本机内存保留，不与电脑预览同步。', style: type(13, context.sub)),
    ],
  );
}

class DevicePanel extends StatelessWidget {
  const DevicePanel(this.api, this.submit, {super.key});
  final AccountPreview api;
  final Submit submit;
  Future<void> change(
    BuildContext context,
    Device target, {
    required bool unbind,
  }) async {
    final running = target.monitor.running;
    final verb = unbind ? '解除配对' : '切换到${target.role.other.label}';
    final effect = unbind ? '原配对凭据将失效。重新关联需要持机人再次确认。' : '新角色不会自动开启麦克风。';
    final stop = running ? '本机模拟监测将停止，已写入部分会模拟封存。取消可继续当前任务。\n\n' : '';
    final ok = await ask(
      context,
      '$verb？',
      '${target.name} · ${target.role.label}\n\n$stop$effect',
      running
          ? unbind
                ? '停止并解绑'
                : '停止并切换'
          : unbind
          ? '确认解绑'
          : '确认切换',
    );
    if (ok && context.mounted) {
      submit(() => api.changeDevice(target, unbind: unbind));
    }
  }

  Future<void> permit(BuildContext context, Device target) async {
    final ok = await ask(
      context,
      '模拟麦克风授权',
      '只更新本机样例权限，不会调用系统麦克风。允许后仍需手动开启。',
      '模拟允许',
    );
    if (context.mounted && api.device == target) {
      submit(() {
        target.monitor.respondToPermission(ok);
        return ok ? '已模拟授权，请在本机手动开启。' : '未授权，麦克风保持关闭。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = api.device!;
    final m = item.monitor;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Surface(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(item.name, style: type(22, context.ink, FontWeight.w700)),
              Text(
                'Android  ·  本机${item.role.label}  ·  已配对',
                style: type(14, context.sub),
              ),
              const SizedBox(height: 16),
              if (item.role == Role.monitor) ...[
                ListenableBuilder(
                  listenable: m,
                  builder: (context, _) => _Summary(m),
                ),
                if (!m.running) ...[
                  const SizedBox(height: 14),
                  if (!m.permitted)
                    ActionButton(
                      '模拟授权麦克风',
                      Icons.mic_none_rounded,
                      () => permit(context, item),
                    )
                  else
                    ActionButton(
                      '开启模拟监测',
                      Icons.mic_none_rounded,
                      () => submit(() {
                        api.startHere();
                        return '演示中，不采集或保存真实声音。';
                      }),
                    ),
                ],
              ] else
                Text(
                  '主控已就绪。本机未开启麦克风。此演示空间暂无其他配对设备。',
                  style: type(14, context.sub),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        ActionButton(
          '切换到${item.role.other.label}',
          Icons.swap_horiz_rounded,
          () => change(context, item, unbind: false),
          secondary: true,
        ),
        TextButton(
          onPressed: () => change(context, item, unbind: true),
          child: Text('解除配对', style: type(15, context.danger, FontWeight.w600)),
        ),
        if (item.role == Role.monitor && (m.running || m.lastInput != null))
          ListenableBuilder(
            listenable: m,
            builder: (context, _) => Readings(m, timeline: true),
          ),
      ],
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary(this.m);
  final Monitor m;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      SizedBox(
        width: 58,
        height: 58,
        child: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox.expand(
              child: CircularProgressIndicator(
                value: m.writing ? 1 : 0,
                backgroundColor: context.line,
                color: context.green,
              ),
            ),
            Icon(
              m.running ? Icons.mic_none_rounded : Icons.mic_off_outlined,
              color: context.green,
            ),
          ],
        ),
      ),
      const SizedBox(width: 16),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(m.state, style: type(17, context.ink, FontWeight.w600)),
            Text(
              m.writing ? '${m.now - m.lastWrite!} 秒前可靠写入' : m.guidance,
              style: type(13, context.sub),
            ),
          ],
        ),
      ),
    ],
  );
}
