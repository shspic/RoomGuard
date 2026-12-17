import 'package:material_ui/material_ui.dart';

import 'monitor.dart';
import 'theme.dart';

class Overview extends StatelessWidget {
  const Overview(
    this.m, {
    super.key,
    required this.timeline,
    required this.onLock,
  });
  final Monitor m;
  final bool timeline;
  final VoidCallback onLock;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('主卧备用机', style: type(24, context.ink, FontWeight.w700)),
                const SizedBox(height: 2),
                Text('红米 K60  ·  本机监测端', style: type(13, context.sub)),
              ],
            ),
          ),
          if (m.paired)
            TextButton.icon(
              onPressed: onLock,
              icon: const Icon(Icons.lock_outline_rounded, size: 18),
              label: const Text('锁定管理页'),
              style: TextButton.styleFrom(
                backgroundColor: context.paper,
                foregroundColor: context.ink,
                side: BorderSide(color: context.line),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 16),
      if (timeline) _Progress(m) else _Hero(m),
      if (m.receipt == LockReceipt.rejected ||
          m.receipt == LockReceipt.unavailable)
        InfoLine(
          m.receipt == LockReceipt.rejected
              ? '未允许主控锁定，已拒绝请求。'
              : '设备未连接，未收到锁定回执。',
          warning: true,
        ),
      InfoLine(
        m.guidance,
        warning:
            m.interrupted ||
            m.full ||
            m.offline ||
            m.endedBy == EndReason.permission,
      ),
      if (!m.running && m.lastInput == null)
        _Checklist(m)
      else
        Readings(m, timeline: timeline),
    ],
  );
}

class InfoLine extends StatelessWidget {
  const InfoLine(this.text, {super.key, this.warning = false});
  final String text;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final color = warning ? context.amber : context.green;
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
      decoration: BoxDecoration(
        color: warning ? context.sand : context.mint,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            warning ? Icons.error_outline : Icons.info_outline,
            size: 18,
            color: color,
          ),
          const SizedBox(width: 7),
          Expanded(child: Text(text, style: type(13, color))),
        ],
      ),
    );
  }
}

class _Hero extends StatelessWidget {
  const _Hero(this.m);
  final Monitor m;

  @override
  Widget build(BuildContext context) {
    final steady = m.quiet || MediaQuery.disableAnimationsOf(context);
    final active = m.running;
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 15),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xff102e3a), Color(0xff0b4144), Color(0xff14515a)],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                m.hasInput ? Icons.graphic_eq : Icons.mic_none_rounded,
                color: seafoam,
                size: 23,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  m.state,
                  style: type(18, Colors.white, FontWeight.w600),
                ),
              ),
            ],
          ),
          if (active) ...[
            const SizedBox(height: 6),
            Text(
              hms(m.elapsed),
              style: type(31, Colors.white, FontWeight.w600).copyWith(
                letterSpacing: 1.5,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 5),
            CustomPaint(
              size: const Size(double.infinity, 56),
              painter: SampleWave(m.hasInput, steady ? 0 : m.now),
            ),
          ] else ...[
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(
                  m.paired ? Icons.verified_user_outlined : Icons.phone_android,
                  size: 34,
                  color: seafoam,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    m.paired ? '本机已配对' : '仅监测这部手机周围的声音',
                    style: type(15, Colors.white),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  active ? '示例波形' : '未采集声音',
                  style: type(12, const Color(0xffb8dadb)),
                ),
              ),
              Expanded(
                child: Text(
                  active ? '本次监测时长' : '不自动开麦',
                  textAlign: TextAlign.end,
                  style: type(12, const Color(0xffb8dadb)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Progress extends StatelessWidget {
  const _Progress(this.m);
  final Monitor m;

  @override
  Widget build(BuildContext context) {
    // 会话时长包含中断，不能拿它推算已存档的音频长度。
    final age = m.lastWrite == null ? null : m.now - m.lastWrite!;
    final color = m.full || m.interrupted ? context.amber : context.green;
    return Surface(
      child: Row(
        children: [
          SizedBox.square(
            dimension: 74,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned.fill(
                  child: ExcludeSemantics(
                    child: CircularProgressIndicator(
                      value: m.writing && age != null
                          ? (1 - age / 10).clamp(0.0, 1.0)
                          : 0,
                      color: color,
                      backgroundColor: context.mint,
                      strokeWidth: 6,
                      strokeCap: StrokeCap.round,
                    ),
                  ),
                ),
                Icon(
                  m.running ? Icons.mic_none_rounded : Icons.phone_android,
                  size: 34,
                  color: color,
                ),
              ],
            ),
          ),
          const SizedBox(width: 20),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(m.state, style: type(18, context.ink, FontWeight.w700)),
                const SizedBox(height: 3),
                if (m.running)
                  Text(
                    hms(m.elapsed),
                    style: type(26, color, FontWeight.w600).copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                Text(
                  !m.running
                      ? '麦克风未启动'
                      : age == null || age > m.elapsed
                      ? '本次尚无写入报告'
                      : '距上次可靠写入  $age 秒',
                  style: type(13, context.sub),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.title, {super.key, this.aside});
  final String title;
  final String? aside;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 18, bottom: 10),
    child: Row(
      children: [
        Expanded(
          child: Text(title, style: type(16, context.ink, FontWeight.w700)),
        ),
        if (aside != null)
          Expanded(
            child: Text(
              aside!,
              textAlign: TextAlign.end,
              style: type(12, context.sub),
            ),
          ),
      ],
    ),
  );
}

class _Checklist extends StatelessWidget {
  const _Checklist(this.m);
  final Monitor m;

  @override
  Widget build(BuildContext context) {
    final steps = [
      ('本机确认配对', m.paired),
      ('麦克风授权', m.permitted),
      ('手动开启监测', false),
    ];
    return Column(
      children: [
        const SectionTitle('开启前检查'),
        Surface(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Column(
            children: [
              for (final (i, step) in steps.indexed)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      CircleAvatar(
                        radius: 13,
                        backgroundColor: step.$2
                            ? context.mint
                            : Theme.of(context).scaffoldBackgroundColor,
                        child: step.$2
                            ? Icon(Icons.check, size: 16, color: context.green)
                            : Text(
                                '${i + 1}',
                                style: type(13, context.sub, FontWeight.w600),
                              ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          step.$1,
                          style: type(15, context.ink, FontWeight.w500),
                        ),
                      ),
                      Text(
                        step.$2
                            ? '已完成'
                            : i == steps.indexWhere((s) => !s.$2)
                            ? '待操作'
                            : '待完成',
                        style: type(13, step.$2 ? context.green : context.sub),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

typedef Reading = ({
  IconData icon,
  String label,
  String value,
  String detail,
  Color color,
});

class Readings extends StatelessWidget {
  const Readings(this.m, {super.key, required this.timeline});
  final Monitor m;
  final bool timeline;

  @override
  Widget build(BuildContext context) {
    final readings = <Reading>[
      (
        icon: Icons.mic_none_rounded,
        label: '麦克风输入',
        value: !m.running
            ? '已停止'
            : m.interrupted
            ? '中断'
            : m.hasInput
            ? '采集中'
            : '等待输入',
        detail: '最近输入  ${m.at(m.lastInput)}',
        color: m.interrupted
            ? context.amber
            : m.hasInput
            ? context.green
            : context.sub,
      ),
      (
        icon: Icons.storage_rounded,
        label: '本机存档',
        value: !m.running
            ? '已停止'
            : m.full
            ? '写入失败'
            : m.interrupted
            ? '待输入'
            : m.writing
            ? '写入中'
            : '等待写入',
        detail: '可靠写入  ${m.at(m.lastWrite)}',
        color: m.full
            ? context.amber
            : m.writing
            ? context.green
            : context.sub,
      ),
      (
        icon: m.offline ? Icons.wifi_off_rounded : Icons.wifi_rounded,
        label: '私网连接',
        value: m.offline ? '已断开' : '已连接',
        detail: '最后报告  ${m.at(m.lastReport)}',
        color: m.offline ? context.amber : context.green,
      ),
      (
        icon: Icons.notifications_none_rounded,
        label: '异常声音提醒',
        value: m.enabled(Setting.alerts)
            ? (m.running && m.hasInput ? '已启用' : '待输入')
            : '未开启',
        detail: m.enabled(Setting.alerts) ? '仅示例状态' : '可在设置中开启',
        color: m.enabled(Setting.alerts) && m.hasInput
            ? context.green
            : context.sub,
      ),
    ];
    return Column(
      children: [
        SectionTitle(timeline ? '运行报告' : '本机状态', aside: '示例时间  ${hms(m.now)}'),
        if (timeline ||
            MediaQuery.textScalerOf(context).scale(14) > 17 ||
            MediaQuery.sizeOf(context).width < 345)
          Surface(
            padding: const EdgeInsets.all(0),
            child: Column(
              children: [
                for (final (i, r) in readings.indexed) ...[
                  if (i > 0)
                    Divider(height: 1, indent: 54, color: context.line),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 12,
                      horizontal: 14,
                    ),
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 16,
                          backgroundColor: context.mint,
                          child: Icon(r.icon, color: context.green, size: 18),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.label,
                                style: type(14, context.ink, FontWeight.w600),
                              ),
                              Text(r.detail, style: type(12, context.sub)),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          r.value,
                          style: type(14, r.color, FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          )
        else
          Surface(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
            child: Column(
              children: [
                for (final row in [0, 2]) ...[
                  if (row > 0) Divider(height: 1, color: context.line),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final r in readings.skip(row).take(2))
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(
                              r == readings[row] ? 0 : 8,
                              12,
                              0,
                              12,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(r.icon, color: context.sub, size: 17),
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        r.label,
                                        style: type(13, context.sub),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  r.value,
                                  style: type(17, r.color, FontWeight.w600),
                                ),
                                const SizedBox(height: 2),
                                Text(r.detail, style: type(12, context.sub)),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

class LockedSummary extends StatelessWidget {
  const LockedSummary(this.m, {super.key});
  final Monitor m;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const SizedBox(height: 22),
      CircleAvatar(
        radius: 36,
        backgroundColor: context.mint,
        child: Icon(Icons.lock_outline_rounded, color: context.green, size: 35),
      ),
      const SizedBox(height: 16),
      Text('管理页已锁定', style: type(23, context.ink, FontWeight.w700)),
      const SizedBox(height: 6),
      Text('主卧备用机  ·  ${m.state}', style: type(15, context.sub)),
      if (m.receipt != LockReceipt.none)
        InfoLine(switch (m.receipt) {
          LockReceipt.pending => '模拟主控正在等待设备回执',
          LockReceipt.locked => '模拟主控收到成功回执，显示已锁定',
          _ => '主控未收到成功回执',
        }),
      const SizedBox(height: 24),
      Surface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('最后可靠写入', style: type(14, context.sub)),
            Text(
              m.at(m.lastWrite),
              style: type(26, context.ink, FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text('最近输入  ${m.at(m.lastInput)}', style: type(14, context.sub)),
            if (m.full || m.interrupted || m.offline || !m.running)
              InfoLine(m.guidance, warning: true),
          ],
        ),
      ),
      const SizedBox(height: 17),
      Text('锁定只限制管理操作。系统停止和撤销权限仍然可用。', style: type(13, context.sub)),
    ],
  );
}
