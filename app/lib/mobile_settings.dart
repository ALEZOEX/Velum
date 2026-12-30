import 'package:flutter/material.dart';

import 'android_protection.dart';
import 'android_updates.dart';
import 'app_version.dart';
import 'arena_icons.dart';
import 'arena_settings.dart';
import 'mobile_routing.dart';
import 'client.dart';
import 'mobile_actions.dart';
import 'mobile_app_scope.dart';
import 'mobile_backup.dart';
import 'mobile_diagnostics.dart';
import 'mobile_updates.dart';

class MobileSettings extends StatelessWidget {
  const MobileSettings({super.key, required this.client, this.updates});
  final VelumClient client;
  final AndroidUpdates? updates;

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

  static Widget badge(
    BuildContext context,
    String icon, {
    bool enabled = true,
  }) {
    final colors = Theme.of(context).colorScheme;
    final tint = enabled ? colors.primary : Theme.of(context).disabledColor;
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: tint.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ArenaGlyph(icon, size: 20, color: tint),
    );
  }

  Widget appearance(
    BuildContext context,
    String title,
    String key,
    List<(String, String)> options,
  ) {
    final selected = client.settings[key];
    final icon = switch (key) {
      'theme' => 'Monitor',
      'themeId' => 'Palette',
      _ => 'Grid',
    };
    final value = options.firstWhere((item) => item.$1 == selected).$2;
    return ListTile(
      leading: badge(context, icon),
      title: Text(title),
      subtitle: Text(value, textAlign: TextAlign.end),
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
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final exclusions = client.exclusions
        .split(RegExp(r'[,\n]'))
        .where((entry) => entry.trim().isNotEmpty)
        .length;
    Widget section(String title, List<Widget> items) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ),
        MobileCard(
          child: Column(
            children: [
              for (int i = 0; i < items.length; i++) ...[
                if (i != 0) const Divider(indent: 16, endIndent: 16),
                items[i],
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
      ],
    );
    final connection = Column(
      children: [
        section('Маршрутизация VPN', [
          MobileRouting(client: client),
          if (client.androidVpn) MobileVpnApps(client: client),
        ]),
        section('Подключение', [
          SwitchListTile(
            secondary: badge(context, 'Power'),
            title: const Text('Подключаться при запуске'),
            subtitle: client.androidVpn
                ? const Text(
                    'Если VPN выключен, Velum попробует подключиться '
                    'к выбранному серверу. '
                    'При возврате из фона обновится только статус. '
                    'Блокировку без VPN включает Android.',
                  )
                : null,
            value: client.settings['autoConnect'] == true,
            onChanged: (value) => save(context, 'autoConnect', value),
          ),
          if (client.androidVpn)
            ListTile(
              leading: badge(context, 'Activity'),
              title: const Text('Диагностика соединения'),
              subtitle: const Text('Состояние VPN и счётчики трафика'),
              trailing: const ArenaGlyph('ChevronRight', size: 20),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => MobileDiagnostics(client: client),
                ),
              ),
            ),
        ]),
        AndroidProtection(client: client),
      ],
    );
    final other = Column(
      children: [
        section('Сеть', [
          SwitchListTile(
            secondary: badge(context, 'Globe'),
            title: const Text('IPv6'),
            value: client.settings['ipv6'] == true,
            onChanged: (value) => save(context, 'ipv6', value),
          ),
          for (final (key, title, icon) in [
            ('dns', 'Сервер DNS', 'Server'),
            ('mtu', 'MTU', 'ArrowDownUp'),
            ('exclusions', 'Напрямую без VPN', 'GitBranch'),
          ])
            ListTile(
              leading: badge(context, icon),
              title: Text(title),
              subtitle: Text(
                key == 'exclusions'
                    ? (exclusions == 0
                          ? 'Домены и сети CIDR'
                          : 'Домены и сети · $exclusions')
                    : client.settings[key].toString(),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const ArenaGlyph('Edit3', size: 19),
              onTap: () => editNetwork(context, key, title),
            ),
        ]),
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
          child: Text(
            'Изменения сети применятся при следующем подключении.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        if (client.androidVpn)
          section('Данные', [
            ListTile(
              leading: badge(context, 'FolderOpen'),
              title: const Text('Резервная копия'),
              subtitle: const Text('Восстановить профили и настройки'),
              trailing: const ArenaGlyph('ChevronRight', size: 20),
              onTap: () {
                if (ModalRoute.of(context)?.isCurrent == false) return;
                Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => MobileBackup(client: client),
                  ),
                );
              },
            ),
          ]),
        section('Оформление', [
          appearance(context, 'Режим темы', 'theme', const [
            ('system', 'Системная'),
            ('dark', 'Тёмная'),
            ('light', 'Светлая'),
          ]),
          appearance(context, 'Тема', 'themeId', [
            for (final item in ArenaSettings.palettes) (item.$1, item.$2),
          ]),
          appearance(context, 'Фон', 'patternId', ArenaSettings.patterns),
        ]),
        if (updates case final owner?) ...[
          MobileCard(
            child: MobileUpdateEntry(client: client, updates: owner),
          ),
          const SizedBox(height: 12),
        ],
        Text('Velum v$appVersion', style: theme.textTheme.bodySmall),
      ],
    );
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: box.maxWidth >= 720
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: connection),
                  const SizedBox(width: 18),
                  Expanded(child: other),
                ],
              )
            : Column(children: [connection, other]),
      ),
    );
  }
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

class MobileVpnApps extends StatelessWidget {
  const MobileVpnApps({
    super.key,
    required this.client,
    this.showScope = false,
  });
  final VelumClient client;
  final bool showScope;

  @override
  Widget build(BuildContext context) {
    final enabled = !client.running && !client.profileSelectionLocked;
    final source = MobileRouting.selectedSource(client);
    final custom =
        source?.approvedRouting != null && source!.androidApps.custom;
    final scope = custom
        ? 'Общий выбор не действует для этой подписки. Откройте «Правила подписки» → «Приложения для этой подписки».'
        : 'Общий выбор для серверов без своего списка';
    return ListTile(
      leading: MobileSettings.badge(context, 'AppWindow', enabled: enabled),
      title: const Text('Приложения VPN'),
      enabled: enabled,
      subtitle: Text(
        [
          if (showScope || custom) scope,
          if (!enabled)
            'Сначала отключите VPN'
          else if (!showScope && !custom)
            'Выбрать приложения на этом устройстве',
        ].join('\n'),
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
              content: Text('Выбор сохранён для следующего подключения.'),
            ),
          );
        }
      },
    );
  }
}
