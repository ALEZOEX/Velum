import 'package:flutter/material.dart';

import 'client.dart';

class MobileCard extends StatelessWidget {
  const MobileCard({super.key, required this.child, this.selected = false});
  final bool selected;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainerLow.withValues(alpha: .96),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: selected
              ? colors.primary.withValues(alpha: .65)
              : colors.secondary.withValues(alpha: .24),
        ),
      ),
      child: child,
    );
  }
}

Future<bool> runMobileAction(
  BuildContext context,
  Future<void> Function() task, {
  VelumClient? command,
}) async {
  String message;
  try {
    await task();
    // Connection commands report errors through the client. A snackbar keeps
    // short-lived failures visible even after the next periodic status poll.
    if (command == null || command.message.isEmpty) return true;
    message = command.message;
  } on FormatException catch (error) {
    message = error.message;
  } catch (_) {
    message = 'Не удалось выполнить действие. Повторите попытку.';
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
  return false;
}

Future<bool> confirmRemoval(BuildContext context, String description) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Подтвердите удаление'),
        content: Text(description),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    ) ??
    false;

Future<String?> editMobileText(
  BuildContext context, {
  required String title,
  required String value,
  String? hint,
  bool multiline = false,
  TextInputType? keyboardType,
}) {
  var text = value;
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      scrollable: true,
      title: Text(title),
      content: TextFormField(
        initialValue: value,
        autofocus: true,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: keyboardType,
        minLines: multiline ? 3 : 1,
        maxLines: multiline ? 6 : 1,
        decoration: InputDecoration(hintText: hint, hintMaxLines: 3),
        onChanged: (value) => text = value,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, text.trim()),
          child: const Text('Сохранить'),
        ),
      ],
    ),
  );
}
