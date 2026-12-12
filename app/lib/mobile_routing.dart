import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_routing.dart';
import 'client.dart';

/// Both entry points open the same editor. This is the saved policy, not a
/// promise that an already running Android service uses the latest settings.
class MobileRouting extends StatelessWidget {
  const MobileRouting({super.key, required this.client, this.compact = false});
  final VelumClient client;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final settings = client.settings;
    final rules = (settings['rules'] as List).length;
    final name = settings['routeProfile'];
    final summary = settings['routeMode'] == 'rules'
        ? '$name · правил $rules'
        : '$name · глобальный режим';
    return ListTile(
      leading: compact
          ? Icon(
              Icons.alt_route_rounded,
              color: Theme.of(context).colorScheme.primary,
            )
          : null,
      title: Text(compact ? 'Маршрутизация' : 'Профили маршрутизации'),
      subtitle: Text(summary, maxLines: 2, overflow: TextOverflow.ellipsis),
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
