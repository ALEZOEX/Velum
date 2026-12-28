import 'package:flutter/material.dart';

/// Explicit entry points into the same private import dialog. No clipboard
/// or camera access takes place while the empty view is being built.
class MobileImportShortcuts extends StatelessWidget {
  const MobileImportShortcuts({
    super.key,
    required this.onAdd,
    required this.onPaste,
    required this.onCamera,
  });

  final VoidCallback onAdd;
  final VoidCallback onPaste;
  final VoidCallback onCamera;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const padding = EdgeInsets.symmetric(horizontal: 8, vertical: 10);
    final add = FilledButton.tonalIcon(
      key: const ValueKey('empty-add'),
      style: FilledButton.styleFrom(
        minimumSize: const Size.square(52),
        padding: padding,
        foregroundColor: colors.primary,
        backgroundColor: colors.primary.withValues(alpha: .13),
      ),
      onPressed: onAdd,
      icon: const Icon(Icons.add_rounded, size: 21),
      label: const Text('Добавить', textAlign: TextAlign.center),
    );
    final paste = FilledButton.icon(
      key: const ValueKey('empty-paste'),
      style: FilledButton.styleFrom(
        minimumSize: const Size.square(52),
        padding: padding,
      ),
      onPressed: onPaste,
      icon: const Icon(Icons.content_paste_rounded, size: 18),
      label: const Text('Вставить ссылку', textAlign: TextAlign.center),
    );
    final camera = Tooltip(
      message: 'Сканировать QR-код',
      excludeFromSemantics: true,
      child: IconButton.filledTonal(
        key: const ValueKey('empty-qr'),
        style: IconButton.styleFrom(
          foregroundColor: colors.primary,
          backgroundColor: colors.primary.withValues(alpha: .13),
          minimumSize: const Size.square(52),
        ),
        onPressed: onCamera,
        icon: const Icon(
          Icons.qr_code_scanner_rounded,
          semanticLabel: 'Сканировать QR-код',
        ),
      ),
    );
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 450),
        child: LayoutBuilder(
          builder: (_, box) {
            final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
            if (box.maxWidth < 304 * scale + 4) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  paste,
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(child: add),
                      const SizedBox(width: 8),
                      camera,
                    ],
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(flex: 4, child: add),
                const SizedBox(width: 8),
                Expanded(flex: 6, child: paste),
                const SizedBox(width: 8),
                camera,
              ],
            );
          },
        ),
      ),
    );
  }
}
