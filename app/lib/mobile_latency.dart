import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_probes.dart';

class MobileLatency extends StatelessWidget {
  const MobileLatency({super.key, required this.client, required this.profile});

  final VelumClient client;
  final Profile profile;

  @override
  Widget build(BuildContext context) {
    final measurement = MobileProbes.lastMeasurement(client, profile);
    if (measurement == null) return const SizedBox.shrink();

    final theme = Theme.of(context);
    return Semantics(
      container: true,
      label: measurement.lastLabel,
      excludeSemantics: true,
      child: Tooltip(
        message: measurement.lastLabel,
        excludeFromSemantics: true,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 80),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              measurement.compact,
              maxLines: 1,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
