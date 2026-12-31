import 'package:flutter/material.dart';

import 'subscription_labels.dart';

/// Edit the same interval using quick choices or an exact minute count.
/// A choice only updates the form. It must not turn on background requests.
class MobileSubscriptionInterval extends StatefulWidget {
  const MobileSubscriptionInterval({
    super.key,
    required this.initialMinutes,
    required this.enabled,
    required this.onChanged,
  });

  final int initialMinutes;
  final bool enabled;
  final ValueChanged<String> onChanged;

  @override
  State<MobileSubscriptionInterval> createState() =>
      _MobileSubscriptionIntervalState();
}

class _MobileSubscriptionIntervalState
    extends State<MobileSubscriptionInterval> {
  late final _minutes = TextEditingController(text: '${widget.initialMinutes}');

  @override
  void dispose() {
    _minutes.dispose();
    super.dispose();
  }

  void _pick(int value) {
    FocusScope.of(context).unfocus();
    _minutes.text = '$value';
    widget.onChanged(_minutes.text);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder(
          valueListenable: _minutes,
          builder: (_, value, _) {
            final current = int.tryParse(value.text.trim(), radix: 10);
            return Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final minutes in subscriptionIntervalPresets)
                  Semantics(
                    selected: minutes == current,
                    child: TextButton(
                      key: ValueKey('interval-$minutes'),
                      style: TextButton.styleFrom(
                        minimumSize: const Size.square(48),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        backgroundColor: minutes == current
                            ? colors.primary
                            : colors.surfaceContainerHigh,
                        foregroundColor: minutes == current
                            ? colors.onPrimary
                            : colors.onSurface,
                      ),
                      onPressed: widget.enabled ? () => _pick(minutes) : null,
                      child: Text(subscriptionIntervalLabel(minutes)),
                    ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 12),
        TextFormField(
          controller: _minutes,
          enabled: widget.enabled,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Интервал, мин',
            errorMaxLines: 4,
          ),
          autovalidateMode: AutovalidateMode.onUserInteraction,
          onChanged: widget.onChanged,
          validator: (value) {
            final n = int.tryParse(value?.trim() ?? '', radix: 10);
            return n == null || n < 15 || n > 10080
                ? 'Укажите от 15 до 10 080 минут.'
                : null;
          },
        ),
      ],
    );
  }
}
