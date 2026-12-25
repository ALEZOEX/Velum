import 'package:flutter/material.dart';

import 'arena_orb.dart';

/// Android measures rates between worker samples. Multiple UI polls may see
/// the same reading, so the time between redraws is not a sampling interval.
class MobileTraffic extends StatelessWidget {
  const MobileTraffic({
    super.key,
    required this.appOnly,
    required this.bytes,
    required this.downloadRate,
    required this.uploadRate,
  });

  final bool appOnly;
  final int bytes;
  final Object? downloadRate;
  final Object? uploadRate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rates = switch ((downloadRate, uploadRate)) {
      (final int down, final int up) when down >= 0 && up >= 0 => (down, up),
      _ => null,
    };
    return Column(
      children: [
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          minTileHeight: 48,
          title: Text(
            appOnly
                ? 'Трафик Velum (UID) за сеанс · ${arenaBytes(bytes)}'
                : 'Трафик VPN-интерфейса за сеанс · ${arenaBytes(bytes)}',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium,
          ),
          subtitle: rates == null
              ? null
              : Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 16,
                  children: [
                    for (final (label, rate) in [
                      ('Приём', rates.$1),
                      ('Отдача', rates.$2),
                    ])
                      Text(
                        '$label ${arenaBytes(rate)}/с',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                  ],
                ),
          childrenPadding: const EdgeInsets.only(bottom: 8),
          children: [
            Text(
              'Принято и отправлено в сумме · $bytes Б',
              textAlign: TextAlign.center,
            ),
            if (rates != null)
              Text(
                'Средняя скорость между двумя последними замерами.',
                style: theme.textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
          ],
        ),
        if (appOnly)
          Text(
            'Весь трафик приложения, включая служебные запросы.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall,
          ),
      ],
    );
  }
}
