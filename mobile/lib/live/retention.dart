import 'package:material_ui/material_ui.dart';

/// 每个产档设备及音源单独计算。只列建议，写入中的片段永远不作为清理目标。
class Retention {
  const Retention(this.days, this.mib);
  final int days, mib;
  static const dayOptions = [0, 7, 30, 90];
  static const sizeOptions = [0, 256, 1024, 4096];
  bool get unlimited => days == 0 && mib == 0;
  String get label =>
      '${days == 0 ? "天数不限" : "$days 天"} · ${mib == 0 ? "空间不限" : "$mib MiB"}';

  List candidates(List clips, DateTime now) {
    if (unlimited) return [];
    final sealed = clips.where((c) => c['state'] != 'writing').toList()
      ..sort((a, b) => (a['end'] as int).compareTo(b['end'] as int));
    final boundary = now.subtract(Duration(days: days)).millisecondsSinceEpoch;
    var total = clips.fold<int>(0, (n, c) => n + (c['bytes'] as int));
    final result = [];
    for (final clip in sealed) {
      if ((days > 0 && clip['end'] <= boundary) ||
          (mib > 0 && total > mib * 1024 * 1024)) {
        result.add(clip);
        total -= clip['bytes'] as int;
      }
    }
    return result;
  }
}

Future<Retention?> pickRetention(
  BuildContext context,
  String source,
  Retention saved,
) {
  int days = saved.days, mib = saved.mib;
  return showDialog<Retention>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) => AlertDialog(
        scrollable: true,
        title: const Text('留存建议'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$source\n按当前音源的全部本机录音计算。先列超期片段，超出空间时从最早的已封存片段开始建议。'),
            const SizedBox(height: 12),
            const Text('保存天数'),
            Wrap(
              spacing: 6,
              children: [
                for (final n in Retention.dayOptions)
                  ChoiceChip(
                    label: Text(n == 0 ? '不限' : '$n 天'),
                    selected: n == days,
                    onSelected: (_) => update(() => days = n),
                  ),
              ],
            ),
            const Text('本机空间'),
            Wrap(
              spacing: 6,
              children: [
                for (final n in Retention.sizeOptions)
                  ChoiceChip(
                    label: Text(n == 0 ? '不限' : '$n MiB'),
                    selected: n == mib,
                    onSelected: (_) => update(() => mib = n),
                  ),
              ],
            ),
            const Text('默认均不限。仅提供清理建议，删除时仍须逐段确认并验证身份。'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, Retention(days, mib)),
            child: const Text('保存并查看'),
          ),
        ],
      ),
    ),
  );
}
