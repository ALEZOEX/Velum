import 'package:flutter/material.dart';

import 'client.dart';
import 'live_routes.dart';
import 'route_catalog_page.dart';
import 'route_dialogs.dart';
import 'route_profiles.dart';
import 'route_preset.dart';
import 'route_rules.dart';

class ArenaRouting extends StatefulWidget {
  const ArenaRouting({super.key, required this.client, required this.onBack});
  final VelumClient client;
  final VoidCallback onBack;
  @override
  State<ArenaRouting> createState() => _ArenaRoutingState();
}

class _ArenaRoutingState extends State<ArenaRouting> {
  VelumClient get client => widget.client;
  bool saving = false;
  bool get locked =>
      saving ||
      client.busy ||
      client.running ||
      client.connecting ||
      client.disconnecting;
  ColorScheme get colors => Theme.of(context).colorScheme;
  Map<String, dynamic>? source;
  late RoutingProfiles profiles;
  late List<String?> warnings;
  final partialConflicts = <int, String>{};
  Set<int> get invalid => profiles.invalidRows;

  @override
  void initState() {
    super.initState();
    // Discover already installed datasets even before the first geo rule.
    // The catalog page handles service errors and offers an explicit retry.
    if (client.catalogAvailable) {
      client.refreshRouteCatalog().catchError((Object _) {});
    }
  }

  void message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> save(
    RoutingProfiles updated, {
    RoutingProfiles? original,
    String? exclusions,
    String? success,
  }) async {
    if (!mounted || locked) return;
    if (original != null && original != profiles) {
      message(
        'Настройки изменились. Повторите действие с актуальным профилем.',
      );
      return;
    }
    setState(() => saving = true);
    try {
      if (exclusions != null) {
        await client.saveExclusions(exclusions);
      } else {
        await client.saveSettings(updated.patch());
      }
      if (success != null) message(success);
    } on FormatException catch (e) {
      message(e.message);
    } catch (_) {
      message('Не удалось сохранить маршрутизацию.');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<void> editRule([int? index]) async {
    final before = profiles;
    final rules = [...before.active.rules];
    final rule = await editRouteRule(
      context,
      client,
      existing: index == null
          ? null
          : invalid.contains(index)
          ? {
              ...rules[index],
              'value': '',
              if (client.androidVpn && rules[index]['type'] == 'process')
                'type': 'domain',
            }
          : rules[index],
    );
    if (rule == null) return;
    if (index == null) {
      // Keep newly added exceptions above a preset's two terminal rows.
      final end = rules.length;
      final terminal =
          end >= 2 &&
          rules[end - 2]['type'] == 'protocol' &&
          rules.last['type'] == 'protocol' &&
          rules[end - 2]['value'] == 'tcp' &&
          rules.last['value'] == 'udp' &&
          rules[end - 2]['action'] == rules.last['action'];
      rules.insert(terminal ? end - 2 : end, rule);
    } else {
      rules[index] = rule;
    }
    await save(
      before.update(before.active.copyWith(rules: rules)),
      original: before,
    );
  }

  Future<void> changeOrder(int index, int? delta) async {
    final before = profiles;
    final rules = [...before.active.rules];
    final rule = rules.removeAt(index);
    if (delta == null) {
      if (!await confirmRouteAction(
        context,
        'Удалить правило №${index + 1}?',
        invalid.contains(index) ? 'Старое правило с ошибкой.' : rule['value']!,
        'Удалить',
      )) {
        return;
      }
    } else {
      rules.insert(index + delta, rule);
    }
    await save(
      before.update(before.active.copyWith(rules: rules)),
      original: before,
    );
  }

  bool get canSwitch =>
      !saving &&
      !client.busy &&
      !client.connecting &&
      !client.disconnecting &&
      (!client.running || !client.activeProfileMismatch);

  Future<void> usePreset() async {
    final before = profiles;
    final preset = await showModalBottomSheet<RoutePreset>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final item in RoutePreset.values)
              ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 10,
                ),
                leading: Icon(switch (item) {
                  RoutePreset.tunnel => Icons.shield_outlined,
                  RoutePreset.except => Icons.call_split,
                  RoutePreset.only => Icons.filter_alt_outlined,
                }),
                title: Text(item.title),
                subtitle: Text(item.hint),
                onTap: () => Navigator.pop(ctx, item),
              ),
          ],
        ),
      ),
    );
    if (!mounted || preset == null || locked) return;
    var input = '';
    if (preset != RoutePreset.tunnel) {
      final values = await routeText(
        context,
        preset.title,
        'Ресурсы',
        lines: 4,
        info: '${preset.hint} По одному в строке или через запятую.',
        action: 'Продолжить',
        validate: (v) {
          preset.expand(v);
          return v;
        },
      );
      if (values == null || !mounted) return;
      input = values;
    }
    final rules = preset.expand(input);
    final name = await routeText(
      context,
      'Новый профиль',
      'Имя профиля',
      initial: preset.title,
      info:
          '${preset.hint} Будет выбран при следующем подключении. Предыдущий профиль сохранится.',
      validate: (v) {
        final n = routeProfileName(v);
        if ([
          before.active,
          ...before.others,
        ].any((p) => p.name.toLowerCase() == n.toLowerCase())) {
          throw const FormatException('Введите другое имя профиля.');
        }
        return n;
      },
    );
    if (name != null) {
      await save(
        before.select(RouteProfile(name, 'rules', rules)),
        original: before,
      );
    }
  }

  Future<void> pickProfile() async {
    final before = profiles;
    final result = await showDialog<(RouteProfile, bool)>(
      context: context,
      builder: (ctx) => SimpleDialog(
        insetPadding: const EdgeInsets.all(12),
        title: const Text('Выбор профиля'),
        children: [
          for (final p in [before.active, ...before.others])
            ListTile(
              selected: p == before.active,
              title: Text(p.name),
              subtitle: Text(
                p.mode == 'rules'
                    ? 'Правил: ${p.rules.length}'
                    : 'Глобальный режим',
              ),
              trailing: p == before.active
                  ? const Icon(Icons.check)
                  : locked
                  ? const Icon(Icons.chevron_right)
                  : IconButton(
                      tooltip: 'Удалить профиль ${p.name}',
                      onPressed: () => Navigator.pop(ctx, (p, true)),
                      icon: const Icon(Icons.delete_outline),
                    ),
              onTap: () => Navigator.pop(ctx, (p, false)),
            ),
        ],
      ),
    );
    if (result == null || !mounted || result.$1 == before.active) return;
    final (profile, remove) = result;
    if (remove &&
        !await confirmRouteAction(
          context,
          'Удалить профиль «${profile.name}»?',
          'Будут удалены только правила этого профиля.',
          'Удалить',
        )) {
      return;
    }
    if (!mounted || before != profiles || !canSwitch) return;
    if (!remove && client.running) {
      final server = client.activeProfile;
      if (!await confirmRouteAction(
        context,
        'Переключить на «${profile.name}»?',
        '${routeImpact(profile, client.exclusions)} Служба переподключится к тому же серверу. Во время перезапуска возможен выход без VPN, если нет системной блокировки.',
        'Переподключиться',
      ))
        return;
      if (!mounted ||
          before != profiles ||
          !canSwitch ||
          !client.running ||
          client.activeProfile != server)
        return;
      setState(() => saving = true);
      try {
        final ok = await client.switchRoutingProfile(profile.name);
        message(
          ok
              ? 'Применён профиль «${profile.name}».'
              : client.message.isEmpty
              ? 'Смена профиля не подтверждена.'
              : client.message,
        );
      } on FormatException catch (e) {
        message(e.message);
      } finally {
        if (mounted) setState(() => saving = false);
      }
      return;
    }
    await save(
      remove ? before.remove(profile) : before.select(profile),
      original: before,
    );
  }

  Future<void> profileAction(String action) async {
    final before = profiles;
    final active = before.active;
    if (action == 'export') return exportRouteProfile(context, active);
    if (action == 'exclusions') {
      final text = await routeText(
        context,
        'Прямые исключения',
        'Домены или сети CIDR',
        initial: client.exclusions,
        lines: 4,
        info: 'По одному в строке. Действуют после правил во всех профилях.',
      );
      if (text != null) await save(before, original: before, exclusions: text);
      return;
    }
    if (action == 'reset') {
      if (await confirmRouteAction(
        context,
        'Сбросить текущий профиль?',
        'Его правила будут удалены и включится глобальный режим. Другие профили и исключения сохранятся.',
        'Сбросить',
      )) {
        await save(
          before.update(RouteProfile(active.name, 'global', [])),
          original: before,
        );
      }
      return;
    }
    RouteProfile? imported;
    if (action == 'import') {
      final accepted = await routeText(
        context,
        'Импорт профиля',
        'JSON маршрутизации Velum',
        lines: 5,
        info: 'Импортируется один профиль без изменения текущего. Ссылки и системные настройки не поддерживаются.',
        action: 'Продолжить',
        validate: (text) {
          imported = RouteProfile.import(
            text,
            android: client.androidVpn,
            catalog: client.routeCatalog,
          );
          return text;
        },
      );
      if (accepted == null || !mounted) return;
    }
    final rename = action == 'rename';
    final initial = switch (action) {
      'import' => imported!.name,
      'rename' => active.name,
      'copy' => '${active.name} (2)',
      'lan' => 'Bypass LAN',
      _ => '',
    };
    final name = await routeText(
      context,
      rename ? 'Переименовать профиль' : 'Имя нового профиля',
      'Имя профиля',
      initial: initial,
      info: action == 'import'
          ? 'Правил в профиле: ${imported!.rules.length}. После импорта выберите его в списке.'
          : action == 'lan'
          ? 'Напрямую пойдут три частные сети IPv4. Новый профиль станет текущим.'
          : rename
          ? null
          : 'Новый профиль станет текущим. Предыдущий останется в списке.',
      validate: (value) {
        final name = routeProfileName(value);
        if ([
          if (!rename) active,
          ...before.others,
        ].any((p) => p.name.toLowerCase() == name.toLowerCase())) {
          throw const FormatException('Такое имя уже есть.');
        }
        return name;
      },
    );
    if (name == null) return;
    final next = switch (action) {
      'import' => before.add(imported!.copyWith(name: name)),
      'rename' => before.update(active.copyWith(name: name)),
      'copy' => before.select(active.copyWith(name: name)),
      'lan' => before.select(
        RouteProfile(name, 'rules', [
          for (final cidr in ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'])
            {'type': 'cidr', 'action': 'direct', 'value': cidr},
        ]),
      ),
      _ => before.select(RouteProfile(name, 'rules', [])),
    };
    await save(
      next,
      original: before,
      success: action == 'import'
          ? 'Профиль «$name» добавлен. Выберите его в списке.'
          : null,
    );
  }

  Widget profileCard() {
    final active = profiles.active;
    final enabled = active.mode == 'rules';
    return Card(
      margin: EdgeInsets.zero,
      color: colors.surfaceContainerLow,
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: ListTile(
                  title: Text(
                    active.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    'Выбор профиля · ${profiles.others.length + 1}',
                  ),
                  onTap: canSwitch ? pickProfile : null,
                  trailing: const Icon(Icons.expand_more),
                ),
              ),
              PopupMenuButton<String>(
                tooltip: 'Действия с профилем',
                onSelected: profileAction,
                itemBuilder: (_) => [
                  for (final entry in const {
                    'new': 'Создать профиль',
                    'rename': 'Переименовать',
                    'copy': 'Дублировать',
                    'lan': 'Добавить Bypass LAN',
                    'import': 'Импорт JSON',
                    'export': 'Экспорт JSON',
                    'exclusions': 'Прямые исключения',
                    'reset': 'Сбросить профиль',
                  }.entries)
                    PopupMenuItem(
                      value: entry.key,
                      enabled: entry.key == 'export'
                          ? invalid.isEmpty
                          : !locked,
                      child: Text(entry.value),
                    ),
                ],
              ),
            ],
          ),
          const Divider(height: 1),
          if (!locked)
            ListTile(
              onTap: usePreset,
              leading: const Icon(Icons.tune),
              title: const Text('Готовые режимы'),
              trailing: const Icon(Icons.chevron_right),
            ),
          SwitchListTile(
            title: const Text('По правилам'),
            value: enabled,
            subtitle: Text(
              enabled
                  ? 'Срабатывает первое совпадение. Проверьте порядок и прямые правила.'
                  : 'Глобальный режим. Сохранённые правила выключены.',
            ),
            onChanged: locked
                ? null
                : (v) => save(
                    profiles.update(
                      active.copyWith(mode: v ? 'rules' : 'global'),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget header() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Row(
          children: [
            IconButton(
              tooltip: 'Назад',
              onPressed: widget.onBack,
              icon: const Icon(Icons.arrow_back),
            ),
            Expanded(
              child: Text(
                'Профили маршрутизации',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
          ],
        ),
        profileCard(),
        Text(
          'DNS перехватывается до правил. Общие прямые исключения действуют после правил.',
          style: TextStyle(color: colors.onSurfaceVariant),
        ),
        if (invalid.isNotEmpty)
          Text(
            'В старых правилах есть ошибки. Исправьте их перед подключением по правилам или экспортом.',
            style: TextStyle(color: colors.error),
          ),
        if (locked && !saving)
          const Text(
            'Выбор профиля переподключит VPN. Для редактирования отключитесь.',
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: locked ? null : () => editRule(),
              icon: const Icon(Icons.add),
              label: const Text('Добавить правило'),
            ),
            if (client.running && !client.androidVpn)
              OutlinedButton.icon(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => LiveRoutes(client: client),
                ),
                icon: const Icon(Icons.hub_outlined),
                label: const Text('Активные маршруты'),
              ),
            OutlinedButton.icon(
              onPressed: invalid.isNotEmpty
                  ? null
                  : () => showRoutePreview(context, client, profiles.active),
              icon: const Icon(Icons.play_arrow_outlined),
              label: const Text('Симуляция'),
            ),
            OutlinedButton.icon(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => RouteCatalogPage(client: client),
                ),
              ),
              icon: const Icon(Icons.public),
              label: const Text('Геобазы'),
            ),
          ],
        ),
        Text(
          profiles.active.rules.isEmpty
              ? 'Правил пока нет'
              : 'Правила · ${profiles.active.rules.length}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
      ],
    );
  }

  Widget ruleRow(int i, double width) {
    final rules = profiles.active.rules;
    final rule = rules[i], type = rule['type']!, action = rule['action']!;
    final missing =
        (type == 'geoip' || type == 'geosite') &&
        !(client.routeCatalog[type]?.contains(rule['value']) ?? false);
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '№${i + 1} · ${invalid.contains(i) ? 'Старое правило' : routeTypes[type]}',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        SelectableText(
          invalid.contains(i)
              ? 'Исправьте или удалите старое правило.'
              : rule['value']!,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        Text(
          routeActions[action]!,
          style: TextStyle(
            color: action == 'block'
                ? colors.error
                : action == 'proxy'
                ? colors.primary
                : colors.tertiary,
          ),
        ),
        if (missing)
          Text(
            'Набор не установлен. Проверьте геобазы перед подключением.',
            style: TextStyle(color: colors.error),
          ),
        if (warnings[i] != null)
          Text(warnings[i]!, style: TextStyle(color: colors.error)),
        if (partialConflicts[i] case final message?)
          Text(message, style: TextStyle(color: colors.onSurfaceVariant)),
      ],
    );
    Widget button(IconData icon, String name, VoidCallback? perform) =>
        IconButton(
          tooltip: '$name №${i + 1}',
          icon: Icon(icon),
          onPressed: locked ? null : perform,
          style: IconButton.styleFrom(minimumSize: const Size.square(48)),
        );
    final actions = Wrap(
      children: [
        button(
          Icons.arrow_upward,
          'Поднять правило',
          i == 0 ? null : () => changeOrder(i, -1),
        ),
        button(
          Icons.arrow_downward,
          'Опустить правило',
          i == rules.length - 1 ? null : () => changeOrder(i, 1),
        ),
        button(Icons.edit_outlined, 'Изменить правило', () => editRule(i)),
        button(
          Icons.delete_outline,
          'Удалить правило',
          () => changeOrder(i, null),
        ),
      ],
    );
    return Card(
      margin: const EdgeInsets.only(top: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
        child: width >= 540
            ? Row(
                children: [
                  Expanded(child: details),
                  actions,
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [details, actions],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) {
      if (!identical(source, client.settings)) {
        source = client.settings;
        profiles = RoutingProfiles.read(
          client.settings,
          android: client.androidVpn,
          retainLegacy: true,
        );
        final rules = profiles.active.rules;
        partialConflicts.clear();
        warnings = invalid.isEmpty
            ? routeWarnings(
                rules,
                onPartialConflict: (i, message) =>
                    partialConflicts[i] = message,
              )
            : List.filled(rules.length, null);
      }
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: LayoutBuilder(
            builder: (context, bounds) => ListView.builder(
              padding: EdgeInsets.fromLTRB(
                16,
                8,
                16,
                client.androidVpn ? 24 : 112,
              ),
              itemCount: profiles.active.rules.length + 1,
              itemBuilder: (context, index) =>
                  index == 0 ? header() : ruleRow(index - 1, bounds.maxWidth),
            ),
          ),
        ),
      );
    },
  );
}
