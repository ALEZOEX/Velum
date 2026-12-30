import 'dart:io';

import 'package:flutter/material.dart';

import 'client.dart';
import 'process_picker.dart';
import 'route_rules.dart';
import 'source_app_policy.dart';
import 'subscription_agent.dart';

const _labels = {
  SourceAppMode.provider: 'Обход',
  SourceAppMode.direct: 'Напрямую',
  SourceAppMode.only: 'Выбранные',
};

String sourceTrafficNotice(Subscription source) {
  final apps = source.sourceApps;
  final count = apps.processes.length;
  final providerDirect =
      source.approvedRouting?.rules.any((rule) => rule['action'] == 'direct') ==
      true;
  return switch (apps.mode) {
    SourceAppMode.provider =>
      providerDirect
          ? 'По правилам подписки часть трафика может идти напрямую и раскрыть ваш IP.'
          : 'В одобренных правилах подписки нет прямого выхода.',
    SourceAppMode.direct => [
      '«Напрямую» · выбрано приложений — $count.',
      directAppNotice(
        source.approvedRouting?.rules ?? const [],
        apps.processes,
        compact: true,
      ),
      if (providerDirect) 'В подписке есть и другие прямые правила.',
      'Прямой выход может раскрыть ваш IP, в том числе через локальный прокси Velum.',
    ].join(' '),
    SourceAppMode.only =>
      '«Выбранные» · через VPN только выбранные приложения ($count). После блокировок остальной трафик TCP и UDP идёт напрямую и может раскрыть ваш IP. $_onlyGuardNotice',
  };
}

const _localProxyNotice =
    'Правила действуют и для локального прокси Velum. Через него трафик тоже может идти напрямую.';

const _onlyGuardNotice =
    'Блокировка соединений неизвестных процессов действует только в TUN. Через локальный прокси такой трафик может выйти напрямую.';

bool _desktop(VelumClient client) =>
    !client.androidVpn && (Platform.isWindows || Platform.isLinux);

String? _blocked(VelumClient client, Subscription source) {
  if (!_desktop(client) ||
      source.approvedRouting == null ||
      !client.subscriptions.contains(source)) {
    return 'Подписка изменилась. Откройте настройки заново.';
  }
  if (client.settings['mode'] != 'tun') {
    return 'Переключитесь в режим TUN, чтобы изменить выбор или вернуть «Обход».';
  }
  if (!client.canChangeSourcePolicy ||
      client.busy ||
      client.updatingSubscriptions.contains(source.id)) {
    return 'Отключите VPN и дождитесь завершения операции.';
  }
  if (!client.supportsSubscriptionRouting) {
    return 'Для правил подписки нужна обновлённая служба Velum.';
  }
  return null;
}

class DesktopSourceApps extends StatelessWidget {
  const DesktopSourceApps({
    super.key,
    required this.client,
    required this.source,
    this.onSaved,
    this.chooseFile = selectProcessFile,
  });

  final VelumClient client;
  final Subscription source;
  final VoidCallback? onSaved;
  final Future<String?> Function({required bool windows}) chooseFile;

  @override
  Widget build(BuildContext context) {
    if (!_desktop(client) || source.approvedRouting == null) {
      return const SizedBox.shrink();
    }
    final apps = source.sourceApps;
    final local = apps.mode != SourceAppMode.provider;
    final blocked = _blocked(client, source);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.apps_rounded),
      title: const Text('Приложения для этой подписки'),
      subtitle: Text(
        [
          if (local)
            sourceTrafficNotice(source)
          else
            'Обход · по одобренным правилам',
          if (local && client.settings['mode'] != 'tun')
            'С этим выбором подключение возможно только в TUN.',
          ?blocked,
        ].join('\n'),
      ),
      trailing: const Icon(Icons.chevron_right),
      enabled: blocked == null,
      onTap: blocked != null
          ? null
          : () async {
              final saved = await showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => _Editor(this),
              );
              if (saved == true) onSaved?.call();
            },
    );
  }
}

String directAppNotice(
  List<RouteRule> rules,
  List<String> processes, {
  bool compact = false,
}) {
  final insertion = directAppInsertion(rules);
  if (insertion == 0) {
    return 'Правило прямого выхода сработает первым, если система определит процесс.';
  }

  // Match exact paths and basenames in one pass. A connection-specific
  // selector (domain, port, sniffed protocol, etc.) cannot cover an app.
  final selected = processes.toSet();
  final total = selected.length;
  final byName = <String, List<String>>{};
  for (final path in selected) {
    final name = path.substring(path.lastIndexOf('/') + 1);
    (byName[name] ??= []).add(path);
  }
  final overlaps = <String>[];
  final transports = <String>{};
  for (var i = 0; i < insertion && selected.isNotEmpty; i++) {
    final rule = rules[i];
    final value = rule['value']!;
    if (rule['type'] == 'process') {
      final before = selected.length;
      if (value.startsWith('/')) {
        selected.remove(value);
      } else {
        selected.removeAll(byName.remove(value) ?? const []);
      }
      if (before == selected.length) {
        continue;
      }
    } else if (rule['type'] != 'protocol' ||
        (value != 'tcp' && value != 'udp') ||
        !transports.add(value)) {
      continue;
    }
    if (!compact && overlaps.length < 3) {
      final target = rule['type'] == 'process'
          ? 'процесс'
          : value.toUpperCase();
      overlaps.add('№ ${i + 1} ($target) — ${routeActions[rule['action']]}');
    }
    if (transports.length == 2) {
      selected.clear();
      break;
    }
  }
  final covered = total - selected.length;
  return [
    if (transports.length == 2)
      'Исключение не изменит маршрут TCP и UDP. Раньше сработают правила подписки.'
    else if (covered > 0 && selected.isEmpty)
      'Исключение не изменит маршрут. Для выбранных приложений раньше сработают правила процессов из подписки.'
    else if (covered > 0)
      'Исключение не изменит маршрут для $covered из $total приложений. Раньше сработают правила процессов из подписки.'
    else if (compact)
      'Для прямого выхода система должна определить процесс. Более ранние правила подписки имеют приоритет.',
    if (!compact)
      'Прямой выход для приложений стоит после последней блокировки (№ $insertion). Маршрут определяет первое совпадение.',
    if (overlaps.isNotEmpty)
      'Сначала проверьте правила ${overlaps.join(', ')}.',
  ].join(' ');
}

class _Editor extends StatefulWidget {
  const _Editor(this.tile);
  final DesktopSourceApps tile;

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  VelumClient get client => widget.tile.client;
  Subscription get source => widget.tile.source;
  late var mode = source.sourceApps.mode;
  late final processes = [...source.sourceApps.processes];
  bool consent = false;
  bool busy = false;
  String? error;

  bool get local => mode != SourceAppMode.provider;
  bool get enabled => !busy && _blocked(client, source) == null;
  bool available(SourceAppMode choice) =>
      choice == SourceAppMode.provider ||
      (client.tunProcessUpdateNotice == null &&
          (choice != SourceAppMode.only || client.supportsProcessRouteGuard));

  bool get canSave =>
      enabled &&
      available(mode) &&
      (local
          ? processes.isNotEmpty && consent
          : source.sourceApps.mode != mode);

  void edit(VoidCallback change) => setState(() {
    change();
    consent = false;
    error = null;
  });

  Future<void> pick() async {
    if (!enabled) return;
    final windows = client.usesWindowsService;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final path = await widget.tile.chooseFile(windows: windows);
      if (path == null) return;
      final value = windows
          ? windowsProcessName(path)
          : await linuxProcessPath(path);
      if (!mounted || _blocked(client, source) != null) return;
      if (processes.any(
        (item) =>
            windows ? item.toLowerCase() == value.toLowerCase() : item == value,
      )) {
        error = 'Приложение уже в списке.';
        return;
      }
      final candidate = SourceAppPolicy(mode, [
        ...processes,
        value,
      ], windows: windows);
      effectiveSourceRouting(source.approvedRouting!, candidate);
      edit(() => processes.add(value));
    } on FormatException catch (problem) {
      error = problem.message;
    } catch (_) {
      error = 'Не удалось добавить файл. Проверьте формат и размер списка.';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save() async {
    if (!canSave || ModalRoute.isCurrentOf(context) != true) return;
    edit(() => busy = true);
    try {
      final apps = local
          ? SourceAppPolicy(mode, processes, windows: client.usesWindowsService)
          : const SourceAppPolicy.provider();
      await client.setSourceApps(source, apps);
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          error = 'Не удалось сохранить выбор. Проверьте список и состояние службы.';
        });
      }
      return;
    }
    if (!mounted) return;
    if (ModalRoute.isCurrentOf(context) == true) {
      Navigator.pop(context, true);
    } else {
      setState(() => busy = false);
    }
  }

  String get description {
    return switch (mode) {
      SourceAppMode.provider => 'Действуют все одобренные правила подписки. Локальный список будет удалён.',
      SourceAppMode.direct => directAppNotice(
        source.approvedRouting!.rules,
        processes,
      ),
      SourceAppMode.only => 'Сначала действуют все блокировки подписки. Затем выбранные приложения идут через VPN, остальной TCP и UDP — напрямую. Другие правила подписки не применяются.',
    };
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: client,
    builder: (context, _) {
      final blocked = _blocked(client, source);
      return PopScope(
        canPop: !busy,
        child: AlertDialog(
          scrollable: true,
          title: const Text('Приложения подписки · TUN'),
          content: SizedBox(
            width: 480,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                if (busy && client.busy)
                  const Text('Сохраняем выбор…')
                else if (blocked != null)
                  Text(blocked)
                else ...[
                  if (source.title.isNotEmpty &&
                      !sensitiveSubscriptionText(source.title))
                    Text(
                      source.title,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  const Text(
                    'Выбор хранится на этом ПК и действует со следующего подключения ко всем серверам этой подписки. Одобренные правила сохраняются без изменений.',
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final entry in _labels.entries)
                        ChoiceChip(
                          label: Text(entry.value),
                          selected: mode == entry.key,
                          onSelected: enabled && available(entry.key)
                              ? (_) => edit(() => mode = entry.key)
                              : null,
                        ),
                    ],
                  ),
                  if (mode != SourceAppMode.direct) Text(description),
                  if (client.tunProcessUpdateNotice case final notice?)
                    Text(notice)
                  else if (!client.supportsProcessRouteGuard)
                    const Text(
                      'Режим «Выбранные» недоступен. Служба не подтвердила блокировку соединений неизвестных процессов.',
                    ),
                  if (local) ...[
                    if (mode == SourceAppMode.only)
                      const Text(
                        'Система может ошибиться при определении процесса, особенно для UDP. Тогда трафик выбранного приложения может выйти напрямую.',
                      )
                    else
                      const Text(
                        'Для игры выберите файл самого игрового процесса. Если система не определит процесс, сработают обычные правила подписки.',
                      ),
                    if (client.usesWindowsService)
                      const Text(
                        'Если другое приложение использует тот же локальный IP и порт до конца UDP-сессии, его трафик может пойти прежним маршрутом, в том числе в обход VPN.',
                      )
                    else
                      const Text(
                        'Если приложения используют общий UDP-сокет или одновременно занимают один локальный IP и порт, Linux может неверно определить владельца. Трафик может выйти в обход VPN. Не используйте правила приложений как аварийную блокировку трафика (kill switch).',
                      ),
                    const Text(_localProxyNotice),
                    if (mode == SourceAppMode.only)
                      const Text(_onlyGuardNotice),
                    const Text(
                      'DNS перехватывается до правил. Выбор приложений не управляет системным DNS.',
                    ),
                    Text(
                      client.usesWindowsService
                          ? 'Имя .exe должно совпадать с точностью до регистра. Правило охватит файлы с этим именем во всех папках.'
                          : 'Выберите исполняемый файл ELF. Учитывается полный путь с регистром букв.',
                    ),
                    for (final value in processes)
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              value,
                              textDirection: TextDirection.ltr,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Убрать из списка',
                            icon: const Icon(Icons.close),
                            onPressed: enabled
                                ? () => edit(() => processes.remove(value))
                                : null,
                          ),
                        ],
                      ),
                    OutlinedButton.icon(
                      onPressed: enabled ? pick : null,
                      icon: const Icon(Icons.add),
                      label: const Text('Выбрать файл'),
                    ),
                    if (mode == SourceAppMode.direct)
                      Semantics(liveRegion: true, child: Text(description)),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: consent,
                      onChanged: enabled && processes.isNotEmpty
                          ? (v) => setState(() => consent = v == true)
                          : null,
                      title: const Text(
                        'Согласен на прямой выход в обход VPN. Он может раскрыть мой реальный IP.',
                      ),
                    ),
                  ],
                  if (error != null)
                    Semantics(liveRegion: true, child: Text(error!)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(context),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: canSave ? save : null,
              child: const Text('Сохранить'),
            ),
          ],
        ),
      );
    },
  );
}
