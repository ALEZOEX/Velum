import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_routing.dart';
import 'client.dart';
import 'mobile_subscription_routing.dart';
import 'route_catalog_page.dart';
import 'route_preset.dart';
import 'route_rules.dart';

/// Both entry points open the same editor. Only the saved settings are known
/// here, since an Android tunnel can outlive the UI.
class MobileRouting extends StatelessWidget {
  const MobileRouting({
    super.key,
    required this.client,
    this.compact = false,
    this.inline = false,
    this.review,
  });
  final VelumClient client;
  final bool compact;
  final bool inline;
  final Widget? review;

  static Subscription? selectedSource(VelumClient client) {
    final id = client.profiles.elementAtOrNull(client.selected)?.subscriptionId;
    return id == null
        ? null
        : client.subscriptions.where((s) => s.id == id).firstOrNull;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) {
      final source = selectedSource(client);
      if (source == null ||
          (source.approvedRouting == null &&
              source.suggestedRouting == null &&
              !source.unsupportedRouting)) {
        return _tile(context);
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SubscriptionRoutingTile(
              client: client,
              source: source,
              compact: compact && inline,
            ),
          ),
          if (source.approvedRouting == null)
            _tile(context)
          else if (review != null)
            review!
          else if (!compact)
            ExpansionTile(
              title: const Text('Общий профиль для остальных серверов'),
              children: [_tile(context)],
            ),
        ],
      );
    },
  );

  String? _geoNotice(List<dynamic> rows) {
    late final catalog = client.routeCatalog;
    for (final (index, row) in rows.indexed) {
      final type = row['type'];
      if (type != 'geoip' && type != 'geosite') continue;
      if (catalog[type]?.contains(row['value']) ?? false) continue;
      // An empty catalog can also mean the inventory hasn't loaded yet.
      return 'Правило №${index + 1} требует ${routeTypes[type]} «${row['value']}». '
          'Перед подключением проверьте набор.';
    }
    return null;
  }

  Widget _tile(BuildContext context) {
    final settings = client.settings;
    final rows = settings['rules'] as List;
    final rules = rows.length;
    final name = settings['routeProfile'];
    final byRules = settings['routeMode'] == 'rules';
    final exceptions = client.exclusions
        .split(RegExp(r'[,\n]'))
        .where((entry) => entry.trim().isNotEmpty)
        .length;
    final mode = byRules ? 'По правилам ($rules)' : 'Глобальный режим';
    final directDefault = byRules && hasBroadDirect(rows);
    final active = client.running || client.connecting || client.disconnecting;
    final saved = [
      if (client.routeSaveWarning.isNotEmpty) client.routeSaveWarning,
      if (active)
        'Профиль для следующего подключения · $name'
      else
        'Сохранённый профиль · $name',
      if (!byRules && rules > 0) '$mode · правила выключены ($rules)' else mode,
      if (directDefault)
        'Есть широкое правило прямого выхода.'
      else
        'По умолчанию трафик VPN идёт через прокси.',
      if (exceptions > 0)
        byRules
            ? 'Прямые исключения ($exceptions) проверяются после правил.'
            : 'Прямые исключения ($exceptions) обходят прокси.',
      if (active) 'Выберите другой профиль для переподключения. Редактирование доступно после отключения.',
    ];
    final summary = [
      if (client.routeSaveWarning.isNotEmpty) client.routeSaveWarning,
      '$name · ${mode.toLowerCase()}',
      if (directDefault)
        'Широкое правило прямого выхода'
      else if (!active && !client.profileSelectionLocked)
        'По умолчанию — через прокси.',
      if (exceptions > 0) 'Прямые исключения · $exceptions',
    ];
    // Keep exception and direct-route warnings expanded. Ordinary global
    // mode needs just one line above the server list on a phone.
    final short =
        inline &&
        compact &&
        !byRules &&
        rules == 0 &&
        exceptions == 0 &&
        client.routeSaveWarning.isEmpty &&
        MediaQuery.textScalerOf(context).scale(14) <= 17;
    final paired =
        short &&
        review != null &&
        MediaQuery.sizeOf(context).width >= 320 &&
        MediaQuery.textScalerOf(context).scale(14) <= 15;
    final tile = ListTile(
      minTileHeight: short ? 48 : null,
      dense: short,
      minLeadingWidth: paired ? 20 : null,
      horizontalTitleGap: paired ? 6 : null,
      contentPadding: paired ? const EdgeInsets.symmetric(horizontal: 8) : null,
      leading: compact
          ? Icon(
              Icons.alt_route_rounded,
              color: Theme.of(context).colorScheme.primary,
            )
          : null,
      title: short
          ? Semantics(
              label: saved.join('\n'),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  const Text('Маршрутизация'),
                  Text(
                    active ? 'При старте · $name' : '$name',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            )
          : Text(compact ? 'Маршрутизация' : 'Профили маршрутизации'),
      // An active name can be 64 characters. Both parents scroll, so let
      // the mode wrap instead of losing it to an ellipsis at large text sizes.
      subtitle: short
          ? null
          : compact
          ? Text(summary.join('\n'), semanticsLabel: saved.join('\n'))
          : Text(saved.join('\n')),
      trailing: paired ? null : const ArenaGlyph('ChevronRight', size: 20),
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (context) => Scaffold(
            body: SafeArea(
              child: ArenaRouting(
                client: client,
                onBack: () => Navigator.pop(context),
              ),
            ),
          ),
        ),
      ),
    );
    if (paired) {
      return Row(
        children: [
          Expanded(flex: 5, child: tile),
          Expanded(flex: 4, child: review!),
        ],
      );
    }
    final notice = byRules ? _geoNotice(rows) : null;
    if (notice == null && review == null) return tile;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?review,
        tile,
        if (notice != null) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(notice, style: Theme.of(context).textTheme.bodyMedium),
          ),
          TextButton(
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => RouteCatalogPage(client: client),
              ),
            ),
            child: const Text('Проверить геобазы'),
          ),
        ],
      ],
    );
  }
}
