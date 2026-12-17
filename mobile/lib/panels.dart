import 'package:material_ui/material_ui.dart';

import 'dashboard.dart';
import 'monitor.dart';
import 'theme.dart';

Future<T?> panel<T>(BuildContext context, String title, Widget child) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: context.paper,
    constraints: const BoxConstraints(maxWidth: 460),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (context) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: type(19, context.ink, FontWeight.w700),
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    ),
  );
}

Future<bool?> question(
  BuildContext context, {
  required String title,
  required String detail,
  required String accept,
  String cancel = '取消',
  bool stop = false,
}) => panel<bool>(
  context,
  title,
  Builder(
    builder: (ctx) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(detail, style: type(15, ctx.sub)),
        const SizedBox(height: 22),
        ActionButton(
          accept,
          stop ? Icons.stop_rounded : Icons.check_rounded,
          () => Navigator.pop(ctx, true),
          stop: stop,
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(cancel),
        ),
      ],
    ),
  ),
);

Future<bool> verify(BuildContext context, String target) async {
  final result = await question(
    context,
    title: '验证身份 · $target',
    detail: '本次仅模拟本机口令或生物识别。无需输入任何密码。未通过时保留原状态。',
    accept: '模拟验证通过',
    cancel: '模拟验证失败',
  );
  if (result == false && context.mounted) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      const SnackBar(
        content: Text('验证未通过，原状态已保留。'),
        duration: Duration(seconds: 2),
      ),
    );
  }
  return result == true;
}

const settings = {
  Setting.quiet: ('低干扰运行', '减少应用动效，保留系统提示', Icons.bedtime_outlined),
  Setting.protectedStop: ('防误触保护', '停止监测和修改设置前先验证', Icons.shield_outlined),
  Setting.remoteLock: ('允许主控锁定管理页', '仅允许已配对主控请求锁定', Icons.lock_outline_rounded),
  Setting.alerts: ('异常声音提醒', '只演示开关，不检测真实声音', Icons.notifications_none_rounded),
};

Future<void> showSettings(BuildContext context, Monitor m) async {
  if (m.locked) return;
  await panel<void>(
    context,
    '监测设置',
    ListenableBuilder(
      listenable: m,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final entry in settings.entries)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                entry.value.$1,
                style: type(15, context.ink, FontWeight.w600),
              ),
              subtitle: Text(entry.value.$2, style: type(12, context.sub)),
              value: m.enabled(entry.key),
              onChanged: (_) async {
                final mustVerify = m.protected;
                if (mustVerify && !await verify(context, '修改设置')) return;
                if (context.mounted) m.change(entry.key, verified: mustVerify);
              },
            ),
          const SizedBox(height: 12),
          ActionButton('完成', Icons.done, () => Navigator.pop(context)),
        ],
      ),
    ),
  );
}

class _DemoAction extends StatelessWidget {
  const _DemoAction(this.title, this.icon, this.perform);
  final String title;
  final IconData icon;
  final VoidCallback perform;
  @override
  Widget build(BuildContext context) => ListTile(
    leading: Icon(icon, color: context.green),
    title: Text(title, style: type(15, context.ink, FontWeight.w500)),
    trailing: Icon(Icons.chevron_right_rounded, color: context.sub),
    contentPadding: EdgeInsets.zero,
    onTap: () {
      Navigator.pop(context);
      perform();
    },
  );
}

Future<void> scenarios(BuildContext context, Monitor m) async {
  await panel<void>(
    context,
    '演示场景',
    Builder(
      builder: (ctx) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('仅改变本页示例。不调用麦克风、系统验证或录音服务。', style: type(14, ctx.sub)),
          if (!m.paired) const InfoLine('请先在主页面确认本机配对。'),
          if (m.paired && !m.locked) ...[
            _DemoAction(
              m.offline ? '恢复私网连接' : '模拟断网',
              Icons.wifi_rounded,
              () => m.setOffline(!m.offline),
            ),
            _DemoAction('模拟主控请求锁定', Icons.lock_outline, m.requestRemoteLock),
          ],
          if (m.running && !m.locked) ...[
            _DemoAction(
              m.full ? '空间已释放，重试写入' : '模拟空间不足',
              Icons.storage_outlined,
              () => m.setFull(!m.full),
            ),
            _DemoAction(
              m.interrupted ? '模拟原会话恢复输入' : '模拟采集中断',
              Icons.mic_off_outlined,
              () => m.setInterrupted(!m.interrupted),
            ),
          ],
          if (m.permitted) ...[
            Divider(color: ctx.line),
            _DemoAction(
              '模拟系统撤销麦克风权限',
              Icons.mic_off_rounded,
              () => m.systemStop(revoke: true),
            ),
          ],
          if (m.running)
            _DemoAction('模拟系统停止', Icons.stop_circle_outlined, m.systemStop),
          if (m.locked && !m.permitted) const InfoLine('请先在本机解锁管理页。'),
          if (m.paired && !m.running && !m.locked)
            const InfoLine('手动开启监测后可模拟采集、写入故障和系统停止。'),
        ],
      ),
    ),
  );
}
