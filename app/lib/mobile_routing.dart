import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_routing.dart';
import 'client.dart';

/// Both entry points open the same editor. Only the saved settings are known
/// here, since an Android tunnel can outlive the UI.
class MobileRouting extends StatelessWidget {
  const MobileRouting({super.key, required this.client, this.compact = false});
  final VelumClient client;
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) => _tile(context),
  );

  Widget _tile(BuildContext context) {
    final settings = client.settings;
    final rules = (settings['rules'] as List).length;
    final name = settings['routeProfile'];
    final byRules = settings['routeMode'] == 'rules';
    final exceptions = client.exclusions
        .split(RegExp(r'[,\n]'))
        .where((entry) => entry.trim().isNotEmpty)
        .length;
    final mode = byRules ? 'По правилам ($rules)' : 'Глобальный режим';
    final directDefault =
        byRules &&
        ['tcp', 'udp'].every(
          (proto) => (settings['rules'] as List).any(
            (r) =>
                r['type'] == 'protocol' &&
                r['value'] == proto &&
                r['action'] == 'direct',
          ),
        );
    final active = client.running || client.connecting || client.disconnecting;
    final saved = [
      if (active)
        'Профиль для следующего подключения · $name'
      else
        'Сохранённый профиль · $name',
      if (!byRules && rules > 0) '$mode · правила выключены ($rules)' else mode,
      if (directDefault)
        'Есть прямые правила для TCP и UDP.'
      else
        'По умолчанию трафик VPN идёт через прокси.',
      if (exceptions > 0)
        byRules
            ? 'Прямые исключения ($exceptions) проверяются после правил.'
            : 'Прямые исключения ($exceptions) обходят прокси.',
      if (active) 'Выберите другой профиль для переподключения. Редактирование доступно после отключения.',
    ];
    final summary = [
      '$name · ${mode.toLowerCase()}',
      if (directDefault)
        'Прямой выход для TCP и UDP'
      else if (!active && !client.profileSelectionLocked)
        'По умолчанию — через прокси.',
      if (exceptions > 0) 'Прямые исключения · $exceptions',
    ];
    return ListTile(
      leading: compact
          ? Icon(
              Icons.alt_route_rounded,
              color: Theme.of(context).colorScheme.primary,
            )
          : null,
      title: Text(compact ? 'Маршрутизация' : 'Профили маршрутизации'),
      // An active name can be 64 characters. Both parents scroll, so let
      // the mode wrap instead of losing it to an ellipsis at large text sizes.
      subtitle: compact
          ? Text(summary.join('\n'), semanticsLabel: saved.join('\n'))
          : Text(saved.join('\n')),
      trailing: const ArenaGlyph('ChevronRight', size: 20),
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
  }
}
