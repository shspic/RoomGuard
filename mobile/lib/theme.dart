import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';

const forest = Color(0xff087c65);
const deep = Color(0xff102e38);
const seafoam = Color(0xff83f0c9);

extension Palette on BuildContext {
  bool get dark => Theme.of(this).brightness == Brightness.dark;
  Color get paper => dark ? const Color(0xff182d34) : Colors.white;
  Color get ink => dark ? const Color(0xfff1f7fa) : const Color(0xff142e36);
  Color get sub => dark ? const Color(0xffa9c3cc) : const Color(0xff596e78);
  Color get line => dark ? const Color(0xff304b51) : const Color(0xffdfe8e9);
  Color get green => dark ? seafoam : forest;
  Color get mint => dark ? const Color(0xff143f3d) : const Color(0xffe4f6f0);
  Color get amber => dark ? const Color(0xffffcc8f) : const Color(0xff95500d);
  Color get sand => dark ? const Color(0xff433626) : const Color(0xfffff3df);
  Color get danger => dark ? const Color(0xffff9e99) : const Color(0xffb53e37);
  Color get stopBg => dark ? const Color(0xff482c2d) : const Color(0xffffedeb);
}

ThemeData roomTheme(bool dark) {
  final scheme = ColorScheme.fromSeed(
    seedColor: forest,
    brightness: dark ? Brightness.dark : Brightness.light,
  ).copyWith(primary: dark ? seafoam : forest);
  return ThemeData(
    colorScheme: scheme,
    fontFamily: kIsWeb ? 'PreviewCN' : null,
    scaffoldBackgroundColor: dark
        ? const Color(0xff0c1e24)
        : const Color(0xfff3f7f7),
    splashFactory: NoSplash.splashFactory,
    useMaterial3: true,
  );
}

TextStyle type(
  double size,
  Color color, [
  FontWeight weight = FontWeight.w400,
]) => TextStyle(fontSize: size, color: color, fontWeight: weight, height: 1.4);

class Surface extends StatelessWidget {
  const Surface({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
  });
  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: padding,
    decoration: BoxDecoration(
      color: context.paper,
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: context.line),
    ),
    child: child,
  );
}

class ActionButton extends StatelessWidget {
  const ActionButton(
    this.label,
    this.icon,
    this.action, {
    super.key,
    this.secondary = false,
    this.stop = false,
  });
  final String label;
  final IconData icon;
  final VoidCallback action;
  final bool secondary;
  final bool stop;

  @override
  Widget build(BuildContext context) => FilledButton(
    onPressed: action,
    style: FilledButton.styleFrom(
      backgroundColor: stop
          ? context.stopBg
          : secondary
          ? context.mint
          : forest,
      foregroundColor: stop
          ? context.danger
          : secondary
          ? context.green
          : Colors.white,
      minimumSize: const Size(0, 50),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 21),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
  );
}

class Logo extends CustomPainter {
  Logo(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 36, size.height / 38);
    final shield = Path()
      ..moveTo(18, 1)
      ..quadraticBezierTo(27, 5, 33, 5)
      ..lineTo(33, 17)
      ..quadraticBezierTo(33, 29, 18, 37)
      ..quadraticBezierTo(3, 29, 3, 17)
      ..lineTo(3, 5)
      ..quadraticBezierTo(10, 5, 18, 1)
      ..close();
    canvas.drawPath(shield, Paint()..color = color);
    final p = Paint()
      ..color = color == forest ? Colors.white : deep
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round;
    for (var i = -2; i <= 2; i++) {
      final x = 18 + i * 4.3;
      final h = 8.5 - 3.4 * i.abs();
      canvas.drawLine(Offset(x, 17.5 - h), Offset(x, 17.5 + h), p);
    }
  }

  @override
  bool shouldRepaint(Logo oldDelegate) => oldDelegate.color != color;
}

class SampleWave extends CustomPainter {
  SampleWave(this.live, this.tick);
  final bool live;
  final int tick;

  @override
  void paint(Canvas canvas, Size size) {
    final middle = size.height / 2;
    final grid = Paint()..color = const Color(0x19aeefdf);
    for (var i = 0; i <= 8; i++) {
      final x = size.width * i / 8;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    canvas.drawLine(Offset(0, middle), Offset(size.width, middle), grid);
    final bars = Paint()
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.4
      ..shader = const LinearGradient(
        colors: [Color(0xff49b8ba), seafoam, Color(0xff50c7d0)],
      ).createShader(Offset.zero & size);
    final count = (size.width / 4.5).floor();
    for (var i = 0; i < count; i++) {
      final t = (i + .5) / count;
      final x = t * size.width;
      double bell(double peak, double width) =>
          math.exp(-math.pow((t - peak) / width, 2));
      final pulse =
          .11 +
          .48 * bell(.12, .034) +
          .94 * bell(.31, .043) +
          .38 * bell(.41, .024) +
          .78 * bell(.58, .033) +
          .48 * bell(.67, .04) +
          .96 * bell(.86, .032);
      final height = live
          ? middle * pulse * (.61 + .33 * math.sin(i * 31.7 + tick * .7).abs())
          : 0.65;
      canvas.drawLine(
        Offset(x, middle - height),
        Offset(x, middle + height),
        bars,
      );
    }
  }

  @override
  bool shouldRepaint(SampleWave oldDelegate) =>
      live != oldDelegate.live || live && tick != oldDelegate.tick;
}
