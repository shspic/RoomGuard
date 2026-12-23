import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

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

Widget field(
  String label,
  TextEditingController input, {
  bool secret = false,
  bool code = false,
  TextInputType? keyboard,
  String? hint,
  ValueChanged<String>? changed,
  int? limit,
}) => TextField(
  key: ValueKey(label),
  controller: input,
  obscureText: secret,
  autocorrect: false,
  enableSuggestions: false,
  autofillHints: null,
  keyboardType: code ? TextInputType.number : keyboard,
  onChanged: changed,
  inputFormatters: [
    if (code) FilteringTextInputFormatter.digitsOnly,
    LengthLimitingTextInputFormatter(code ? 6 : limit ?? (secret ? 128 : 254)),
  ],
  decoration: InputDecoration(
    labelText: label,
    hintText: hint,
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
  ),
);

class Choices extends StatelessWidget {
  const Choices(this.labels, this.selected, this.choose, {super.key});
  final List<String> labels;
  final int selected;
  final ValueChanged<int> choose;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      for (final (index, label) in labels.indexed)
        Expanded(
          child: Semantics(
            selected: index == selected,
            child: TextButton(
              style: TextButton.styleFrom(
                backgroundColor: index == selected ? context.mint : null,
                foregroundColor: index == selected
                    ? context.green
                    : context.sub,
                minimumSize: const Size(0, 46),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => choose(index),
              child: Text(label),
            ),
          ),
        ),
    ],
  );
}
