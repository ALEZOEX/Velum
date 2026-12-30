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
import 'route_catalog_page.dart';
import 'route_preset.dart';

/// The catalog opens directly from Settings and from the Home routes sheet.
/// Reading the cached inventory here must not trigger a fetch or policy change.
class MobileGeoCatalog extends StatelessWidget {
  const MobileGeoCatalog({super.key, required this.client});

  final VelumClient client;

  @override
  Widget build(BuildContext context) {
    final entries = client.datasets;
    final installed = entries.where((entry) => entry.installed).length;
    final updates = entries.where((entry) => entry.updateAvailable).length;
    final issues = entries.where((entry) => entry.issue != null).length;
    return ListTile(
      leading: MobileSettings.badge(context, 'Globe'),
      title: const Text('Геобазы'),
      subtitle: Text(
        [
          'GeoIP и GeoSite',
          if (entries.isNotEmpty) 'Установлено $installed из ${entries.length}',
          if (updates > 0) 'Обновлений $updates',
          if (issues > 0) 'С ошибками $issues',
        ].join(' · '),
      ),
      trailing: const ArenaGlyph('ChevronRight', size: 20),
      onTap: () {
        FocusScope.of(context).unfocus();
        Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => RouteCatalogPage(client: client),
          ),
        );
      },
    );
  }
}

class MobileSettings extends StatefulWidget {
  const MobileSettings({
    super.key,
    required this.client,
    this.updates,
    this.onSubscriptions,
  });
  final VelumClient client;
  final AndroidUpdates? updates;
  final VoidCallback? onSubscriptions;

  @override
  State<MobileSettings> createState() => _MobileSettingsState();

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
}

class _MobileSettingsState extends State<MobileSettings> {
  VelumClient get client => widget.client;
  final search = TextEditingController();
  LocalHistoryEntry? history;
  String query = '';

  void filter(String input) {
    if (input.isEmpty) {
      history?.remove();
      return;
    }
    if (history == null) {
      history = LocalHistoryEntry(
        impliesAppBarDismissal: false,
        onRemove: () {
          if (history == null) return;
          history = null;
          search.clear();
          FocusScope.of(context).unfocus();
          setState(() => query = '');
        },
      );
      ModalRoute.of(context)!.addLocalHistoryEntry(history!);
    }
    setState(() => query = input.trim().toLowerCase().replaceAll('ё', 'е'));
  }

  @override
  void dispose() {
    final entry = history;
    history = null;
    entry?.remove();
    search.dispose();
    super.dispose();
  }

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
    final icon = switch (key) {
      'theme' => 'Monitor',
      'themeId' => 'Palette',
      _ => 'Grid',
    };
    final value = options.firstWhere((item) => item.$1 == selected).$2;
    return ListTile(
      leading: MobileSettings.badge(context, icon),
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
    final terms = query.split(RegExp(r'\s+'));
    bool matches(String words) =>
        terms.every(words.toLowerCase().replaceAll('ё', 'е').contains);
    var found = false;
    Widget section(
      String title,
      List<(String, Widget)> entries, {
      Widget? footer,
    }) {
      final items = [
        for (final (keywords, item) in entries)
          if (matches('$title $keywords')) item,
      ];
      if (items.isEmpty) return const SizedBox.shrink();
      found = true;
      return Column(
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
          ?footer,
          const SizedBox(height: 12),
        ],
      );
    }

    const games = 'игры игровые готовые режимы';
    const geo = 'гео геобазы геофайлы geoip geosite каталог наборы';
    final gameModes = [
      if (client.catalogAvailable)
        for (final mode in GeoRoutePreset.values)
          if (mode != GeoRoutePreset.ru) mode,
    ];
    final presets = [
      games,
      geo,
      for (final mode in gameModes) mode.summary,
    ].join(' ');
    final gameMatch = query.isEmpty || matches(games)
        ? null
        : gameModes
              .where((mode) => matches('$games ${mode.summary}'))
              .firstOrNull;
    final protection =
        client.androidVpn &&
        matches(
          'Защита Android Kill Switch killswitch блокировка без VPN постоянный VPN настройки VPN в Android если VPN не восстановился',
        );
    final network = section(
      'Сеть',
      [
        (
          'IPv6',
          SwitchListTile(
            secondary: MobileSettings.badge(context, 'Globe'),
            title: const Text('IPv6'),
            value: client.settings['ipv6'] == true,
            onChanged: (value) => save(context, 'ipv6', value),
          ),
        ),
        for (final (key, title, icon) in [
          ('dns', 'Сервер DNS', 'Server'),
          ('mtu', 'MTU', 'ArrowDownUp'),
          ('exclusions', 'Напрямую без VPN', 'GitBranch'),
        ])
          (
            '$title ${key == "exclusions" ? "домены сети исключения CIDR обход" : ""}',
            ListTile(
              leading: MobileSettings.badge(context, icon),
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
          ),
      ],
      footer: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
        child: Text(
          'Изменения сети применятся при следующем подключении.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
    final source = MobileRouting.selectedSource(client);
    final hasSubscriptionRules =
        source != null &&
        (source.approvedRouting != null ||
            source.suggestedRouting != null ||
            source.unsupportedRouting);
    final locked =
        client.busy ||
        client.running ||
        client.connecting ||
        client.disconnecting;
    final connection = Column(
      children: [
        section(
          'Маршрутизация VPN',
          [
            (
              'Профили маршрутизации $presets правила ${hasSubscriptionRules ? 'подписки' : ''}',
              MobileRouting(client: client),
            ),
            if (client.androidVpn)
              (
                'Приложения VPN выбор приложений',
                MobileVpnApps(client: client),
              ),
            if (client.catalogAvailable)
              ('$geo скачать обновить базы', MobileGeoCatalog(client: client)),
          ],
          footer: query.isNotEmpty && (matches(games) || gameMatch != null)
              ? Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(
                    [
                      if (source?.approvedRouting != null)
                        'Раскройте «Общий профиль для остальных серверов».',
                      if (gameMatch != null)
                        'Правила для доменов: ${gameMatch.summary}',
                      if (locked)
                        '«Готовые режимы» для игр доступны после отключения VPN, когда завершатся текущие операции.'
                      else
                        'Для игр откройте «Готовые режимы» в профилях маршрутизации.',
                    ].join(' '),
                  ),
                )
              : null,
        ),
        section('Подключение', [
          (
            'Подключаться при запуске автозапуск автоподключение',
            SwitchListTile(
              secondary: MobileSettings.badge(context, 'Power'),
              title: const Text('Подключаться при запуске'),
              subtitle: client.androidVpn
                  ? const Text(
                      'Если VPN выключен, подключиться к выбранному серверу. '
                      'При возврате из фона только обновить статус.',
                    )
                  : null,
              value: client.settings['autoConnect'] == true,
              onChanged: (value) => save(context, 'autoConnect', value),
            ),
          ),
          if (client.androidVpn)
            (
              'Диагностика соединения трафик состояние VPN',
              ListTile(
                leading: MobileSettings.badge(context, 'Activity'),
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
            ),
        ]),
        if (protection) ...[
          if (query.isNotEmpty)
            const Text(
              'Kill Switch в Android — блокировка соединений без VPN.',
            ),
          AndroidProtection(client: client),
        ],
      ],
    );
    final showVersion = matches('Velum версия');
    final showUpdate =
        widget.updates != null && matches('Обновление Velum версия');
    final other = Column(
      children: [
        network,
        if (client.androidVpn)
          section('Данные', [
            (
              'Резервная копия восстановить профили и настройки бэкап',
              ListTile(
                leading: MobileSettings.badge(context, 'FolderOpen'),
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
            ),
          ]),
        section('Оформление', [
          (
            'Режим темы светлая тёмная системная',
            appearance(context, 'Режим темы', 'theme', const [
              ('system', 'Системная'),
              ('dark', 'Тёмная'),
              ('light', 'Светлая'),
            ]),
          ),
          (
            'Тема цвет палитра',
            appearance(context, 'Тема', 'themeId', [
              for (final item in ArenaSettings.palettes) (item.$1, item.$2),
            ]),
          ),
          (
            'Фон узор',
            appearance(context, 'Фон', 'patternId', ArenaSettings.patterns),
          ),
        ]),
        if (widget.updates case final owner? when showUpdate) ...[
          MobileCard(
            child: MobileUpdateEntry(client: client, updates: owner),
          ),
          const SizedBox(height: 12),
        ],
        if (showVersion)
          Text('Velum v$appVersion', style: theme.textTheme.bodySmall),
      ],
    );
    const manageSubscriptions = 'Управление подписками';
    final subscriptions =
        query.isNotEmpty &&
        widget.onSubscriptions != null &&
        matches(
          '$manageSubscriptions Подписки подписка подписку провайдер '
          'источники обновить удалить изменить ссылка ссылку адрес',
        );
    final empty =
        !found && !subscriptions && !protection && !showVersion && !showUpdate;
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: search,
              onChanged: filter,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autocorrect: false,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => FocusScope.of(context).unfocus(),
              decoration: InputDecoration(
                hintText: 'Поиск настроек',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: history == null
                    ? null
                    : IconButton(
                        tooltip: 'Очистить поиск',
                        onPressed: () => filter(''),
                        icon: const Icon(Icons.clear),
                      ),
              ),
            ),
            if (subscriptions)
              ListTile(
                title: const Text(manageSubscriptions),
                subtitle: const Text('Перейти на вкладку «Подписки»'),
                trailing: const ArenaGlyph('ChevronRight', size: 20),
                onTap: widget.onSubscriptions,
              ),
            if (empty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    'Ничего не найдено. Попробуйте «сеть» или «игры».',
                  ),
                ),
              ),
            if (box.maxWidth >= 720 && query.isEmpty)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: connection),
                  const SizedBox(width: 18),
                  Expanded(child: other),
                ],
              )
            else ...[
              connection,
              other,
            ],
          ],
        ),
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
