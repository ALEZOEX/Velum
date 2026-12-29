import 'package:flutter/material.dart';

/// null selects discovery, false keeps the original URL and true forces Xray.
/// Only an explicit user choice should change a saved format.
class SubscriptionFormatPicker extends StatelessWidget {
  const SubscriptionFormatPicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.allowAutomatic = true,
  });

  final bool? value;
  final ValueChanged<bool?>? onChanged;
  final bool allowAutomatic;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    runSpacing: 4,
    children: [
      for (final (mode, label) in [
        if (allowAutomatic) (null, 'Автоматически'),
        (false, 'Только исходная ссылка'),
        (true, 'Полный список Xray'),
      ])
        ChoiceChip(
          label: Text(label),
          materialTapTargetSize: MaterialTapTargetSize.padded,
          visualDensity: VisualDensity.standard,
          selected: value == mode,
          onSelected: onChanged == null
              ? null
              : (select) {
                  if (select) onChanged!(mode);
                },
        ),
    ],
  );
}
