import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_settings.dart';
import 'arena_routing.dart';
import 'client.dart';
import 'mobile_actions.dart';
import 'mobile_app_scope.dart';

class MobileSettings extends StatelessWidget {
  const MobileSettings({super.key, required this.client});
  final VelumClient client;

  Future<void> save(BuildContext context, String key, Object value) async {
    await runMobileAction(context, () => client.saveSettings({key: value}));
  }

  Future<void> editNetwork(
    BuildContext context,
    String key,
    String title,
  ) async {
    final initial = key == 'exclusions'
        ? client.exclusions
        : client.settings[key].toString();
    final value = await editMobileText(
      context,
      title: title,
      value: initial,
      hint: switch (key) {
        'exclusions' => 'example.org\n192.0.2.0/24',
        'dns' => 'https://1.1.1.1/dns-query',
        _ => '1280–9000',
      },
      keyboardType: key == 'mtu' ? TextInputType.number : null,
      multiline: key == 'exclusions',
    );
    if (!context.mounted || value == null) return;
    if (key == 'exclusions') {
      await runMobileAction(context, () => client.saveExclusions(value));
    } else if (key == 'mtu') {
      final mtu = int.tryParse(value);
      if (mtu == null || mtu < 1280 || mtu > 9000) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Введите MTU от 1280 до 9000.')),
        );
        return;
      }
      await save(context, key, mtu);
    } else {
      await save(
        context,
        key,
        value.isEmpty ? defaultSettings['dns'] as String : value,
      );
    }
  }

  Widget appearance(
    BuildContext context,
    String title,
    String key,
    List<(String, String)> options,
  ) {
    final selected = client.settings[key];
    return ListTile(
      title: Text(title),
      subtitle: Text(options.firstWhere((item) => item.$1 == selected).$2),
      trailing: const ArenaGlyph('ChevronRight', size: 20),
      onTap: () async {
        final next = await showDialog<String>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(title),
            insetPadding: const EdgeInsets.all(16),
            children: [
              for (final (id, name) in options)
                ListTile(
                  title: Text(name),
                  selected: selected == id,
                  trailing: selected == id ? const Icon(Icons.check) : null,
                  onTap: () => Navigator.pop(context, id),
                ),
            ],
          ),
        );
        if (context.mounted && next != null) await save(context, key, next);
      },
    );
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(12),
    children: [
      MobileCard(
        child: Column(
          children: [
            SwitchListTile(
              title: const Text('Подключаться при запуске'),
              value: client.settings['autoConnect'] == true,
              onChanged: (value) => save(context, 'autoConnect', value),
            ),
            const Divider(),
            SwitchListTile(
              title: const Text('IPv6'),
              value: client.settings['ipv6'] == true,
              onChanged: (value) => save(context, 'ipv6', value),
            ),
            ListTile(
              title: const Text('Профили маршрутизации'),
              subtitle: Text(client.settings['routeProfile'] as String),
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
            ),
            if (client.androidVpn)
              ListTile(
                title: const Text('Приложения VPN'),
                enabled: !client.running && !client.profileSelectionLocked,
                subtitle: Text(
                  client.running || client.profileSelectionLocked
                      ? 'Сначала отключите VPN'
                      : 'Выбрать приложения на этом устройстве',
                ),
                trailing: const ArenaGlyph('ChevronRight', size: 20),
                onTap: () async {
                  final saved = await Navigator.push<bool>(
                    context,
                    MaterialPageRoute(builder: (_) => const MobileAppScope()),
                  );
                  if (saved == true && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Выбор сохранён для следующего подключения.',
                        ),
                      ),
                    );
                  }
                },
              ),
            for (final (key, title) in [
              ('dns', 'Сервер DNS'),
              ('mtu', 'MTU'),
              ('exclusions', 'Напрямую без VPN'),
            ])
              ListTile(
                title: Text(title),
                subtitle: Text(
                  key == 'exclusions'
                      ? (client.exclusions.isEmpty
                            ? 'Домены и сети CIDR'
                            : client.exclusions)
                      : client.settings[key].toString(),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const ArenaGlyph('Edit3', size: 19),
                onTap: () => editNetwork(context, key, title),
              ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.all(14),
        child: Text(
          'Изменения сети применятся при следующем подключении.',
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      MobileCard(
        child: Column(
          children: [
            appearance(context, 'Тема', 'themeId', [
              for (final item in ArenaSettings.palettes) (item.$1, item.$2),
            ]),
            appearance(context, 'Фон', 'patternId', ArenaSettings.patterns),
          ],
        ),
      ),
    ],
  );
}

Future<void> showMobileLogs(BuildContext context, VelumClient client) async {
  final ok = await runMobileAction(context, client.refreshLogs);
  if (!ok || !context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => SafeArea(
      child: FractionallySizedBox(
        heightFactor: .85,
        child: Column(
          children: [
            ListTile(
              title: const Text('Журнал VPN'),
              trailing: IconButton(
                tooltip: 'Закрыть журнал',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ),
            const Divider(),
            Expanded(
              child: client.logs.isEmpty
                  ? const Center(child: Text('Журнал пуст'))
                  : ListView.separated(
                      padding: const EdgeInsets.all(16),
                      itemCount: client.logs.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 12),
                      itemBuilder: (_, index) {
                        final row = client.logs[index];
                        return Text(
                          '${row['time'] ?? ''}  ${row['level'] ?? ''}\n${row['message'] ?? ''}',
                          style: const TextStyle(
                            fontFamily: 'ArenaMono',
                            fontSize: 13,
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    ),
  );
}
