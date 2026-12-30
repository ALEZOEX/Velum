import 'package:flutter/material.dart';

import 'client.dart';
import 'desktop_source_apps.dart';
import 'geo_file_picker.dart';
import 'live_routes.dart';
import 'mobile_subscription_routing.dart';
import 'route_catalog_page.dart';
import 'route_dataset.dart';
import 'route_dialogs.dart';
import 'route_exchange.dart';
import 'route_feeds.dart';
import 'route_lookup.dart';
import 'route_profiles.dart';
import 'route_preset.dart';
import 'route_preset_list.dart';
import 'route_rules.dart';

enum _OrderAction { up, down, move, delete }

enum _ProfileInput { file, geoPreset }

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
  _ProfileInput? pendingInput;
  bool get pickingProfile => pendingInput != null;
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
    Map<String, String>? feeds,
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
        await client.saveSettings({...updated.patch(), 'routeFeeds': ?feeds});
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

  Future<void> changeOrder(int index, _OrderAction action) async {
    final before = profiles;
    final rules = [...before.active.rules];
    final rule = rules.removeAt(index);
    if (action == _OrderAction.move) {
      final last = rules.length;
      final position = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
          insetPadding: const EdgeInsets.all(16),
          title: Text('Переместить правило №${index + 1}?'),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                '${routeActions[rule['action']]} · ${rule['value']}\n\n'
                'Порядок изменится во всём списке (1–${last + 1}). '
                'Сработает первое совпадение.',
              ),
            ),
            if (index != 0)
              TextButton(
                onPressed: () => Navigator.pop(context, 0),
                child: const Text('В начало списка'),
              ),
            if (index != last)
              TextButton(
                onPressed: () => Navigator.pop(context, last),
                child: const Text('В конец списка'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Отмена'),
            ),
          ],
        ),
      );
      if (position == null) return;
      rules.insert(position, rule);
    } else if (action == _OrderAction.delete) {
      final description = invalid.contains(index)
          ? 'Старое правило с ошибкой.'
          : rule['value']!;
      final removesLastProxy =
          before.active.mode == 'rules' &&
          rule['action'] == 'proxy' &&
          !rules.any((r) => r['action'] == 'proxy') &&
          hasDirectFallback(rules);
      if (!await confirmRouteAction(
        context,
        'Удалить правило №${index + 1}?',
        removesLastProxy
            ? '$description\n\nПравил для прокси не останется. Если другие правила не сработают, трафик TCP и UDP пойдёт напрямую. Это может раскрыть ваш IP.'
            : description,
        'Удалить',
      )) {
        return;
      }
    } else {
      rules.insert(action == _OrderAction.up ? index - 1 : index + 1, rule);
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
      (!client.running ||
          (client.activeProfile.isNotEmpty &&
              !client.activeProfileMismatch &&
              !client.usingSubscriptionRouting &&
              profiles.others.isNotEmpty));

  Future<void> usePreset() async {
    final before = profiles;
    final owner = client;
    final preset = await showModalBottomSheet<RoutingChoice>(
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
                  RoutePreset.list => Icons.playlist_add,
                }),
                title: Text(item.title),
                subtitle: Text(item.summary),
                onTap: () => Navigator.pop(ctx, item),
              ),
            if (owner.catalogAvailable) ...[
              const Divider(),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                child: Text(
                  'Профили с геобазами',
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                child: Text(
                  'Сохраняются без включения. При выборе такого профиля '
                  'адреса из GeoIP RU могут увидеть ваш обычный IP.',
                ),
              ),
              for (final item in GeoRoutePreset.values)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 8,
                  ),
                  leading: Icon(
                    item == GeoRoutePreset.ru
                        ? Icons.public
                        : Icons.sports_esports_outlined,
                  ),
                  title: Text(item.title),
                  subtitle: Text(item.summary),
                  onTap: () => Navigator.pop(ctx, item),
                ),
            ],
          ],
        ),
      ),
    );
    if (!mounted || preset == null || locked || !identical(client, owner)) {
      return;
    }
    if (before != profiles || !identical(source, client.settings)) {
      message('Настройки изменились. Выберите режим ещё раз.');
      return;
    }
    if (before.others.length >= 49) {
      message('Допускается до 50 профилей маршрутизации.');
      return;
    }
    if (preset is GeoRoutePreset) {
      return profileAction('import', geo: preset);
    }
    if (preset is! RoutePreset) return;
    late final List<RouteRule> rules;
    if (preset == RoutePreset.list) {
      final rows = await editRouteList(context);
      if (rows == null || !mounted || locked) return;
      rules = rows;
    } else if (preset == RoutePreset.tunnel) {
      rules = preset.expand('');
    } else {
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
      if (values == null || !mounted || locked) return;
      rules = preset.expand(values);
    }
    final info = preset == RoutePreset.list
        ? routeListSummary(rules)
        : preset.hint;
    final name = await routeText(
      context,
      'Новый профиль',
      'Имя профиля',
      initial: preset.title,
      action: preset == RoutePreset.list && rules.first['action'] == 'direct'
          ? 'Разрешить и сохранить'
          : 'Сохранить',
      info:
          '$info Новый профиль будет выбран при следующем подключении. Предыдущий профиль сохранится.',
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
    if (!mounted || name == null) return;
    if (locked) {
      message('Профиль не сохранён. Отключитесь и повторите действие.');
      return;
    }
    await save(
      before.select(RouteProfile(name, 'rules', rules)),
      original: before,
    );
  }

  Future<void> pickProfile() async {
    final before = profiles;
    final result = await showDialog<(RouteProfile, String)>(
      context: context,
      builder: (ctx) => SimpleDialog(
        insetPadding: const EdgeInsets.all(12),
        title: const Text('Выбор профиля'),
        children: [
          for (final p in [before.active, ...before.others])
            ListTile(
              selected: p == before.active,
              leading: client.routeFeeds.containsKey(p.name)
                  ? IconButton(
                      tooltip: 'Обновить подписку ${p.name}',
                      onPressed: () => Navigator.pop(ctx, (p, 'refresh')),
                      icon: const Icon(Icons.cloud_sync_outlined),
                    )
                  : null,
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
                      onPressed: () => Navigator.pop(ctx, (p, 'delete')),
                      icon: const Icon(Icons.delete_outline),
                    ),
              onTap: () => Navigator.pop(ctx, (p, 'select')),
            ),
        ],
      ),
    );
    if (result == null || !mounted || before != profiles) return;
    final (profile, action) = result;
    if (action == 'refresh') {
      if (locked || profile == before.active) {
        message(
          'Для обновления отключитесь и выберите другой профиль. Обновлять можно только неактивные правила.',
        );
        return;
      }
      return fetchPolicy(before, existing: profile);
    }
    if (profile == before.active) return;
    final remove = action == 'delete';
    if (remove &&
        !await confirmRouteAction(
          context,
          'Удалить профиль «${profile.name}»?',
          client.routeFeeds.containsKey(profile.name)
              ? 'Удалятся профиль и сохранённая ссылка подписки. Для восстановления понадобится исходная ссылка.'
              : 'Будут удалены только правила этого профиля.',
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
      )) {
        return;
      }
      if (!mounted ||
          before != profiles ||
          !canSwitch ||
          !client.running ||
          client.activeProfile != server) {
        return;
      }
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
    if (!remove &&
        profile.mode == 'rules' &&
        profile.rules.any((r) => r['action'] == 'direct') &&
        !await confirmRouteAction(
          context,
          'Разрешить прямой выход?',
          '${routeImpact(profile, client.exclusions)} Проверьте правила до подключения.',
          'Выбрать профиль',
        )) {
      return;
    }
    await save(
      remove ? before.remove(profile) : before.select(profile),
      feeds: remove ? (client.routeFeeds..remove(profile.name)) : null,
      original: before,
    );
  }

  Future<void> fetchPolicy(
    RoutingProfiles before, {
    RouteProfile? existing,
  }) async {
    void reportFailure(String reason) {
      message(existing == null ? reason : 'Профиль не заменён. $reason');
    }

    bool canContinue() {
      // Settings may have changed before the next ListenableBuilder frame.
      if (before != profiles || !identical(source, client.settings)) {
        message(
          'Настройки изменились. Повторите действие с актуальным профилем.',
        );
        return false;
      }
      if (locked) {
        message('Повторите обновление после отключения и завершения операций.');
        return false;
      }
      return true;
    }

    final feeds = client.routeFeeds;
    final input = existing == null
        ? await routeText(
            context,
            'Подписка на правила',
            'HTTPS-ссылка',
            info: 'Загрузим один профиль. Обновление вручную в списке профилей. Ссылка хранится локально и попадает в полную резервную копию.',
            action: 'Проверить',
            validate: (v) => routeFeedUrl(v.trim()).toString(),
          )
        : feeds[existing.name];
    if (!mounted || input == null || !canContinue()) return;
    final url = routeFeedUrl(input);
    setState(() => saving = true);
    late final RouteProfile downloaded;
    try {
      downloaded = await client.downloadRouting(url);
    } on FormatException catch (e) {
      reportFailure(e.message);
      return;
    } catch (_) {
      reportFailure('Не удалось проверить подписку. Повторите попытку позже.');
      return;
    } finally {
      if (mounted) setState(() => saving = false);
    }
    if (!mounted || !canContinue()) return;
    final name =
        existing?.name ??
        await routeText(
          context,
          'Имя подписки',
          'Имя профиля',
          initial: downloaded.name,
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
    if (name == null || !mounted || !canContinue()) return;
    final candidate = downloaded.copyWith(name: name);
    if (candidate.export() == existing?.export()) {
      message('Профиль уже актуален.');
      return;
    }
    if (!await reviewRouteUpdate(
      context,
      candidate,
      url.host,
      replacing: existing != null,
    )) {
      return;
    }
    if (!mounted || !canContinue()) return;
    // Inactive profiles can be stored without their datasets. A fresh feed
    // must still pass import checks if the catalog changed during review.
    try {
      routeRules(
        candidate.rules,
        android: client.androidVpn,
        catalog: client.routeCatalog,
      );
    } on FormatException catch (e) {
      reportFailure(e.message);
      return;
    }
    final next = existing == null
        ? before.add(candidate)
        : RoutingProfiles(before.active, [
            for (final p in before.others) p == existing ? candidate : p,
          ]);
    await save(
      next,
      original: before,
      feeds: feeds..[name] = input,
      success: 'Подписка «$name» сохранена. Активный профиль не изменён.',
    );
  }

  // Diagnose only. Never return a profile validated against uninstalled data.
  List<RouteDataset> _requiredFileDatasets(String text) {
    final entries = client.datasets;
    if (!entries.any((entry) => !entry.installed && entry.canInstall)) {
      return [];
    }
    try {
      final preview = previewRoutingImport(
        text,
        android: client.androidVpn,
        catalog: {
          for (final type in ['geoip', 'geosite'])
            type: {
              for (final entry in entries)
                if (entry.type == type && (entry.installed || entry.canInstall))
                  entry.name,
            },
        },
      );
      final ids = {
        for (final rule in preview.profile.rules)
          if (rule['type'] == 'geoip' || rule['type'] == 'geosite')
            "${rule['type']}:${rule['value']}",
      };
      // Recheck even the datasets already installed when the file was read.
      return [
        for (final entry in entries)
          if (ids.contains(entry.id)) entry,
      ];
    } on FormatException {
      return [];
    }
  }

  Future<void> profileAction(String selection, {GeoRoutePreset? geo}) async {
    if (!mounted || pickingProfile) return;
    final fromFile = selection == 'importFile';
    final action = fromFile ? 'import' : selection;
    final before = profiles;
    final owner = client;
    bool current() =>
        mounted &&
        identical(client, owner) &&
        identical(source, client.settings) &&
        before == profiles &&
        !locked &&
        (ModalRoute.of(context)?.isCurrent ?? true);

    final active = before.active;
    if (action == 'subscribe') return fetchPolicy(before);
    if (action == 'export') return exportRouteProfile(context, active);
    if (action == 'share') {
      final format = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const Text('Экспорт ссылки'),
          children: [
            for (final item in ['Happ', 'INCY'])
              ListTile(
                title: Text(item),
                onTap: () => Navigator.pop(ctx, item),
              ),
          ],
        ),
      );
      if (!mounted || format == null) return;
      try {
        return await exportRouteProfile(
          context,
          active,
          format: format == 'Happ'
              ? RouteExportFormat.happ
              : RouteExportFormat.incy,
        );
      } on FormatException catch (e) {
        message(e.message);
        return;
      }
    }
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
      if (!current()) return;
      late RoutingImportPreview preview;
      String validate(String text) {
        preview = previewRoutingImport(
          text,
          android: owner.androidVpn,
          catalog: owner.routeCatalog,
        );
        return text;
      }

      if (fromFile || geo != null) {
        final String? text;
        setState(() {
          pendingInput = fromFile ? _ProfileInput.file : _ProfileInput.geoPreset;
        });
        try {
          if (geo != null) {
            // Only inspect local data. Installation always needs a user action.
            await owner.refreshRouteCatalog();
            text = geo.profile.export();
          } else {
            text = await pickRoutingProfileFile(android: owner.androidVpn);
          }
        } catch (error) {
          if (current()) {
            message(switch (error) {
              _ when geo != null => 'Не удалось проверить геобазы.',
              FormatException() => error.message,
              _ => 'Не удалось открыть файл профиля.',
            });
          }
          return;
        } finally {
          if (mounted) setState(() => pendingInput = null);
        }
        if (!current() || text == null) return;
        try {
          validate(text);
        } on FormatException {
          // Only show trusted catalog names, never raw errors from the file.
          final required = _requiredFileDatasets(text);
          final missing = required.where((entry) => !entry.installed);
          if (missing.isEmpty) {
            message(
              geo == null
                  ? 'Профиль не импортирован. Активный профиль не изменён. '
                        'Проверьте JSON и доступность наборов в разделе «Геобазы».'
                  : 'Нужные наборы недоступны. Проверьте раздел «Геобазы». '
                        'Активный профиль не изменён.',
            );
            return;
          }
          if (!mounted) return;
          final open = await confirmRouteAction(
            context,
            'Нужны геобазы',
            'Профиль не импортирован. Активный профиль не изменён.\n\n'
                '${missing.map((entry) => entry.title).join("\n")}\n\n'
                'В разделе «Геобазы» скачайте эти наборы или выберите '
                '«Импорт геобаз из файла». Когда наборы будут готовы, '
                'нажмите «Продолжить импорт профиля».',
            'Открыть геобазы',
          );
          if (!open || !mounted || !current()) return;
          final resume = await Navigator.push<bool>(
            context,
            MaterialPageRoute<bool>(
              builder: (_) => RouteCatalogPage(
                client: owner,
                importIds: required.map((entry) => entry.id).toSet(),
              ),
            ),
          );
          if (resume != true || !mounted) return;
          if (!current()) {
            if (identical(client, owner) &&
                (ModalRoute.of(context)?.isCurrent ?? true)) {
              message(
                'Настройки изменились. Повторите импорт с актуальным профилем.',
              );
            }
            return;
          }
          // Use the original bounded text, never reopen a potentially
          // replaced file. Revalidate every rule with the current catalog.
          try {
            validate(text);
          } on FormatException {
            message(
              'Не все геобазы доступны. Проверьте наборы и повторите импорт. '
              'Активный профиль не изменён.',
            );
            return;
          }
        }
      } else {
        final accepted = await routeText(
          context,
          'Импорт профиля',
          'JSON или ссылка',
          lines: 5,
          info: 'Вставьте профиль Velum, Happ или INCY. Профиль сохранится без активации.',
          action: 'Продолжить',
          validate: validate,
        );
        if (accepted == null || !current()) return;
      }
      if (!mounted) return;
      final review = preview.review;
      if (review != null &&
          !await reviewExternalRules(
            context,
            preview.profile,
            client.exclusions,
            review,
          )) {
        return;
      }
      if (!mounted || !current()) return;
      imported = preview.profile;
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
      info: geo != null
          ? geo.confirmation
          : action == 'import'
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
    if (imported != null) {
      if (!current()) return;
      // The installed datasets may have changed during review.
      try {
        routeRules(
          imported.rules,
          android: client.androidVpn,
          catalog: client.routeCatalog,
        );
      } on FormatException {
        message(
          'Профиль не импортирован. Активный профиль не изменён. '
          'Проверьте доступность нужных наборов в разделе «Геобазы».',
        );
        return;
      }
    }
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
    final feeds = client.routeFeeds;
    if (rename && feeds.containsKey(active.name)) {
      final url = feeds.remove(active.name)!;
      feeds[name] = url;
    }
    await save(
      next,
      original: before,
      feeds: feeds,
      success: action == 'import'
          ? 'Профиль «$name» добавлен. Выберите его в списке.'
          : null,
    );
  }

  Widget profileCard() {
    final active = profiles.active;
    final enabled = active.mode == 'rules';
    return Card(
      // A disabled mode switch must not enlarge the profile picker's
      // accessibility target to the entire card during a live session.
      semanticContainer: false,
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
                enabled: !pickingProfile,
                onSelected: profileAction,
                itemBuilder: (_) => [
                  for (final entry in const {
                    'new': 'Создать профиль',
                    'rename': 'Переименовать',
                    'copy': 'Дублировать',
                    'lan': 'Добавить Bypass LAN',
                    'import': 'Импорт JSON или ссылки',
                    'importFile': 'Импорт из файла',
                    'export': 'Экспорт JSON',
                    'subscribe': 'Подписка на правила',
                    'share': 'Экспорт в Happ / INCY',
                    'exclusions': 'Прямые исключения',
                    'reset': 'Сбросить профиль',
                  }.entries)
                    PopupMenuItem(
                      value: entry.key,
                      enabled: ['export', 'share'].contains(entry.key)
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
              enabled: !pickingProfile,
              onTap: pickingProfile ? null : usePreset,
              leading: const Icon(Icons.tune),
              title: const Text('Готовые режимы'),
              subtitle: client.catalogAvailable
                  ? const Text('Списки, GeoIP и игровые сервисы')
                  : null,
              trailing: pendingInput == _ProfileInput.geoPreset
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        semanticsLabel: 'Проверяем профиль',
                      ),
                    )
                  : const Icon(Icons.chevron_right),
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

  Subscription? get approvedSource {
    final id = client.profiles.elementAtOrNull(client.selected)?.subscriptionId;
    return client.subscriptions
        .where((s) => s.id == id && s.approvedRouting != null)
        .firstOrNull;
  }

  Widget sessionCard() {
    final mismatch = client.activeProfileMismatch;
    final unconfirmed = client.subscriptionRoutingUnconfirmed;
    final source = approvedSource;
    return Card(
      margin: EdgeInsets.zero,
      child: ListTile(
        leading: const Icon(Icons.alt_route_rounded),
        title: Text(
          unconfirmed
              ? 'Служба не подтвердила правила подписки'
              : mismatch
              ? 'Подключён другой сервер'
              : 'Действуют правила подписки',
        ),
        subtitle: Text(
          unconfirmed
              ? 'Сервер совпадает, но правила могли измениться. Отключите VPN и проверьте настройки подписки.'
              : mismatch
              ? 'Правила выбранного сервера могут отличаться от действующих. Для смены профиля отключитесь.'
              : [
                  if (source != null && !client.androidVpn)
                    sourceTrafficNotice(source),
                  'Чтобы вернуть общий профиль, отключитесь и откройте правила в настройках подписки.',
                ].join('\n'),
        ),
        trailing: mismatch || source == null
            ? null
            : const Icon(Icons.chevron_right),
        onTap: mismatch || source == null
            ? null
            : () => showSubscriptionRouting(context, client, source),
      ),
    );
  }

  Widget header({bool sessionOnly = false}) {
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
        if (sessionOnly)
          sessionCard()
        else ...[
          if (approvedSource case final subscription?)
            DesktopSourceApps(client: client, source: subscription),
          profileCard(),
          if (client.routeSaveWarning.isNotEmpty)
            Text(client.routeSaveWarning, style: TextStyle(color: colors.error)),
          if (profiles.active.mode == 'rules' &&
              hasBroadDirect(profiles.active.rules))
            Text(
              'Есть широкое правило прямого выхода. Проверьте его порядок.',
              style: TextStyle(color: colors.error),
            ),
          if (saving) const LinearProgressIndicator(),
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
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (!sessionOnly)
              FilledButton.icon(
                onPressed: locked ? null : () => editRule(),
                icon: const Icon(Icons.add),
                label: const Text('Добавить правило'),
              ),
            if (client.running)
              OutlinedButton.icon(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => LiveRoutes(client: client),
                ),
                icon: const Icon(Icons.hub_outlined),
                label: const Text('Активные маршруты'),
              ),
            if (!sessionOnly)
              OutlinedButton.icon(
                onPressed: invalid.isNotEmpty
                    ? null
                    : () => showRoutePreview(context, client, profiles.active),
                icon: const Icon(Icons.play_arrow_outlined),
                label: Text(
                  approvedSource != null && !client.androidVpn
                      ? 'Симуляция общего профиля'
                      : 'Симуляция',
                ),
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
      ],
    );
  }

  Widget ruleRow(int i, double width, bool filtered) {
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
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        button(
          Icons.arrow_upward,
          'Поднять правило',
          filtered || i == 0 ? null : () => changeOrder(i, _OrderAction.up),
        ),
        button(
          Icons.arrow_downward,
          'Опустить правило',
          filtered || i == rules.length - 1
              ? null
              : () => changeOrder(i, _OrderAction.down),
        ),
        button(Icons.edit_outlined, 'Изменить правило', () => editRule(i)),
        button(
          Icons.delete_outline,
          'Удалить правило',
          () => changeOrder(i, _OrderAction.delete),
        ),
        if (rules.length > 1 && invalid.isEmpty)
          Tooltip(
            message: 'Переместить правило №${i + 1}',
            child: TextButton(
              onPressed: locked
                  ? null
                  : () => changeOrder(i, _OrderAction.move),
              child: const Text('Переместить'),
            ),
          ),
      ],
    );
    return Card(
      key: ValueKey(i),
      margin: const EdgeInsets.only(top: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
        child: width >= 640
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
          child: client.running &&
                  (client.activeProfileMismatch || client.usingSubscriptionRouting)
              ? ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 112),
                  children: [header(sessionOnly: true)],
                )
              : LayoutBuilder(
                  builder: (context, bounds) => _RuleList(
                    key: ValueKey(profiles.active.name),
                    profiles: profiles,
                    header: header(),
                    bottomPadding: client.androidVpn ? 24 : 112,
                    row: (index, filtered) =>
                        ruleRow(index, bounds.maxWidth, filtered),
                  ),
                ),
        ),
      );
    },
  );
}

class _RuleList extends StatefulWidget {
  const _RuleList({
    super.key,
    required this.profiles,
    required this.header,
    required this.bottomPadding,
    required this.row,
  });

  final RoutingProfiles profiles;
  final Widget header;
  final double bottomPadding;
  final Widget Function(int index, bool filtered) row;

  @override
  State<_RuleList> createState() => _RuleListState();
}

class _RuleListState extends State<_RuleList> {
  final search = TextEditingController();
  String action = '';
  bool byAddress = false;

  @override
  void didUpdateWidget(_RuleList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.profiles.active.rules.isEmpty) reset();
  }

  void reset() {
    search.clear();
    byAddress = false;
    action = '';
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Widget filters() => Row(
    children: [
      Expanded(
        child: TextField(
          controller: search,
          textInputAction: TextInputAction.search,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: byAddress ? 'Домен или IP' : 'Поиск правил',
            hintText: byAddress ? 'cdn.example.org' : 'Значение, тип, №',
            prefixIcon: search.text.isEmpty ? const Icon(Icons.search) : null,
            suffixIcon: search.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Очистить поиск',
                    icon: const Icon(Icons.close),
                    onPressed: () => setState(search.clear),
                  ),
          ),
        ),
      ),
      PopupMenuButton<String>(
        tooltip: 'Фильтр по действию',
        icon: Icon(action.isEmpty ? Icons.filter_list : Icons.filter_alt),
        onSelected: (value) => setState(() => action = value),
        itemBuilder: (_) => [
          for (final entry in const {
            '': 'Все действия',
            ...routeActions,
          }.entries)
            CheckedPopupMenuItem(
              value: entry.key,
              checked: entry.key == action,
              child: Text(entry.value),
            ),
        ],
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final rules = widget.profiles.active.rules;
    final query = search.text.trim().toLowerCase();
    final filtered = query.isNotEmpty || action.isNotEmpty;
    final actionLabel = action.isEmpty ? '' : ' · ${routeActions[action]}';
    Set<int>? matches;
    var invalidAddress = false;
    if (byAddress && query.isNotEmpty) {
      try {
        matches = routeLookup(widget.profiles, search.text);
      } on FormatException {
        invalidAddress = true;
        matches = const {};
      }
    }

    bool includes(int i, RouteRule rule) {
      if (action.isNotEmpty && action != rule['action']) return false;
      if (matches != null) return matches.contains(i);
      return query.isEmpty ||
          query == '№${i + 1}' ||
          query == rule['action'] ||
          query == routeActions[rule['action']]!.toLowerCase() ||
          (!widget.profiles.invalidRows.contains(i) &&
              (rule['value']!.toLowerCase().contains(query) ||
                  routeTypes[rule['type']]!.toLowerCase().contains(query)));
    }

    // Keep diagnostics, edits and deletes indexed into the complete profile.
    final visible = [
      for (final (i, rule) in rules.indexed)
        if (includes(i, rule)) i,
    ];
    return ListView.builder(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.fromLTRB(16, 8, 16, widget.bottomPadding),
      itemCount: visible.length + 1,
      itemBuilder: (context, index) {
        if (index != 0) return widget.row(visible[index - 1], filtered);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            widget.header,
            if (rules.length > 1 || filtered || byAddress) ...[
              filters(),
              Align(
                alignment: Alignment.centerLeft,
                child: FilterChip(
                  label: const Text('По адресу'),
                  selected: byAddress,
                  onSelected: (value) => setState(() => byAddress = value),
                ),
              ),
            ],
            if (byAddress)
              const Text(
                'Поиск по доменным правилам или по IP и сетям CIDR. '
                'Фактический маршрут зависит и от других условий.',
              ),
            if (invalidAddress)
              Text(
                'Введите один домен или IP без ссылки, порта и маски сети.',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              )
            else
              Text(
                rules.isEmpty
                    ? 'Правил пока нет'
                    : filtered
                    ? 'Найдено ${visible.length} из ${rules.length}$actionLabel'
                    : 'Правила · ${rules.length}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            if (filtered)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  Text(
                    rules.length > 1 && widget.profiles.invalidRows.isEmpty
                        ? 'Стрелки доступны без фильтров. «Переместить» меняет порядок во всём списке.'
                        : 'Стрелки доступны без фильтров.',
                  ),
                  TextButton(
                    onPressed: () => setState(reset),
                    child: const Text('Сбросить фильтры'),
                  ),
                ],
              ),
          ],
        );
      },
    );
  }
}
