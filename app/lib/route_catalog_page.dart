import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'geo_file_match.dart';
import 'geo_file_picker.dart';
import 'route_dataset.dart';
import 'route_dialogs.dart';

enum _Status {
  all('Все наборы'),
  installed('Установлены'),
  missing('Не скачаны'),
  updates('Есть обновление'),
  errors('С ошибками');

  const _Status(this.label);
  final String label;

  bool matches(RouteDataset entry) => switch (this) {
    all => true,
    installed => entry.installed,
    missing => !entry.installed && entry.issue == null,
    updates => entry.updateAvailable,
    errors => entry.issue != null,
  };
}

class RouteCatalogPage extends StatefulWidget {
  const RouteCatalogPage({
    super.key,
    required this.client,
    this.importIds = const {},
  });
  final Set<String> importIds;
  final VelumClient client;

  @override
  State<RouteCatalogPage> createState() => _RouteCatalogPageState();
}

class _RouteCatalogPageState extends State<RouteCatalogPage>
    with WidgetsBindingObserver {
  final search = TextEditingController();
  var status = _Status.all;
  bool loading = false;
  String? error;
  Map<String, RouteDataset>? selection;
  bool batching = false;
  bool importing = false;
  Object? _fileImport;
  Object? _versionOperation;
  bool stop = false;
  final results = <String>[];

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed &&
        (batching || _versionOperation != null)) {
      setState(() => stop = true);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    load();
  }

  @override
  void didUpdateWidget(RouteCatalogPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.client, oldWidget.client)) return;
    // A native picker or write can still complete after a client switch.
    if (_fileImport != null || _versionOperation != null) {
      _fileImport = _versionOperation = null;
      importing = batching = loading = false;
    }
    if (!loading && !batching) load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    search.dispose();
    super.dispose();
  }

  Future<void> load([RouteDataset? entry]) async {
    if (loading || batching) return;
    if (entry != null) {
      final client = widget.client;
      final session = client.diagnosticSession;
      FocusScope.of(context).unfocus();
      final accepted = await confirmRouteAction(
        context,
        'Скачать ${entry.title}?',
        'Источник — raw.githubusercontent.com/MetaCubeX/meta-rules-dat.\nОбъём — ${entry.size} байт. Служба проверит SHA-256 перед установкой.',
        'Скачать',
      );
      if (!mounted ||
          !accepted ||
          loading ||
          client != widget.client ||
          session != client.diagnosticSession ||
          !client.datasets.contains(entry)) {
        return;
      }
    }
    setState(() {
      loading = true;
      error = null;
      results.clear();
    });
    try {
      await widget.client.refreshRouteCatalog(install: entry?.id);
    } on FormatException catch (e) {
      error = e.message;
    } finally {
      if (mounted) setState(() => loading = false);
    }
    if (entry != null) showResult(entry);
  }

  void showResult(RouteDataset entry) {
    final result = error ?? 'Набор установлен и проверен.';
    _showMessage('${entry.title} — $result');
  }

  void _showMessage(String message) {
    if (mounted && ModalRoute.isCurrentOf(context) == true) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> installFile(RouteDataset entry) async {
    if (loading || batching || !entry.canInstall) return;
    FocusScope.of(context).unfocus();
    final route = ModalRoute.of(context);
    final client = widget.client;
    final session = client.diagnosticSession;
    bool current() =>
        mounted &&
        route?.isCurrent == true &&
        widget.client == client &&
        session == client.diagnosticSession &&
        client.datasets.contains(entry);

    if (!current()) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => _FileDialog(entry),
    );
    if (!mounted || accepted != true || loading || batching) return;
    setState(() => loading = true);
    String? failure;
    try {
      const stale = FormatException('Каталог изменился. Выберите набор снова.');
      if (!current()) throw stale;
      final data = await pickGeoFile(android: client.androidVpn);
      if (!mounted || data == null) return;
      if (!current()) throw stale;
      await client.importGeoFile(entry, data);
    } on FormatException catch (e) {
      failure = e.message;
    } finally {
      if (mounted) setState(() => loading = false);
    }
    // A successful installation replaces the inventory. Recheck the
    // recipient of the receipt, not the identity of the previous row.
    if (!mounted ||
        widget.client != client ||
        session != client.diagnosticSession) {
      return;
    }
    error = failure;
    results.clear();
    showResult(entry);
  }

  // The dialog approves bytes matched to the catalog, never paths or URLs.
  // Each successful write returns new RouteDataset instances. Rebind by ID
  // only if the approval still refers to exactly the same revision.
  Future<void> importFiles() async {
    if (loading || batching) return;
    FocusScope.of(context).unfocus();
    final client = widget.client;
    final session = client.diagnosticSession;
    final operation = Object();
    final selected = client.selected;
    final server = client.profiles.elementAtOrNull(selected)?.fingerprint;
    final catalog = client.datasets;
    final route = ModalRoute.of(context);
    bool sameClient() =>
        mounted &&
        _fileImport == operation &&
        session == client.diagnosticSession;
    const changed = FormatException(
      'Каталог или подключение изменились. Выберите файл заново.',
    );
    bool current() {
      if (!sameClient() || route?.isCurrent != true) return false;
      if (client.selected != selected ||
          client.profiles.elementAtOrNull(selected)?.fingerprint != server) {
        throw changed;
      }
      return true;
    }

    var installed = 0;
    var total = 0;
    var skipped = 0;
    setState(() {
      // Keep the previous receipt until the retry produces a new result.
      _fileImport = operation;
      loading = true;
    });
    try {
      final data = await pickGeoFile(android: client.androidVpn);
      if (data == null || !current()) return;
      final files = await matchGeoFiles(catalog, data);
      if (!mounted || !current()) return;
      if (!identical(catalog, client.datasets)) throw changed;
      final pending = files.where((f) => f.entry.canInstall).toList();
      total = pending.length;
      skipped = files.length - total;
      if (pending.isEmpty) {
        error = null;
        results
          ..clear()
          ..add('Все наборы из файла уже установлены.');
        if (selection != null) _showMessage(results.single);
        return;
      }
      final accepted = await showDialog<bool>(
        context: context,
        builder: (_) =>
            _ConfirmFiles([for (final file in pending) file.entry], skipped),
      );
      if (accepted != true || !current()) return;
      if (!identical(catalog, client.datasets)) throw changed;
      setState(() {
        selection = null;
        error = null;
        results.clear();
        stop = false;
        importing = batching = true;
      });
      for (final (:entry, :bytes) in pending) {
        if (!current()) return;
        if (stop) {
          results.add('Установка остановлена.');
          break;
        }
        final row = _approvedEntry(client, entry, checkIssue: true);
        if (row == null) throw changed;
        setState(() {
          results
            ..clear()
            ..add(
              'Установка — ${installed + 1} из ${pending.length}. ${row.title}',
            );
        });
        try {
          await client.importGeoFile(row, bytes);
        } on FormatException catch (e) {
          throw FormatException('${row.title} — ${e.message}');
        }
        if (!sameClient()) return;
        installed++;
        results
          ..clear()
          ..add('Установлено из файла — $installed из ${pending.length}.');
      }
    } on FormatException catch (failure) {
      if (sameClient()) {
        results.clear();
        if (importing) {
          results.add(
            'Установка прервана. Установлено — $installed из $total.',
          );
        }
        error = failure.message;
        if (selection != null) _showMessage(failure.message);
      }
    } finally {
      if (mounted && _fileImport == operation) {
        setState(() {
          if (!sameClient()) {
            error = null;
            results.clear();
          } else if (importing) {
            if (skipped > 0) {
              results.add('Пропущено актуальных наборов — $skipped.');
            }
            if (installed < total) {
              results.add(
                client.datasets.isEmpty
                    ? 'Обновите список геобаз и снова выберите файл.'
                    : 'Выберите тот же файл, чтобы продолжить. '
                          'Актуальные наборы пропустим.',
              );
            }
          }
          _fileImport = null;
          importing = batching = loading = false;
        });
      }
    }
  }

  RouteDataset? _approvedEntry(
    VelumClient client,
    RouteDataset approved, {
    required bool checkIssue,
  }) {
    final current = client.datasets
        .where((e) => e.id == approved.id)
        .firstOrNull;
    if (current == null ||
        current.sha256 != approved.sha256 ||
        current.version != approved.version ||
        current.size != approved.size ||
        current.installed != approved.installed ||
        (checkIssue && current.issue != approved.issue) ||
        !current.canInstall) {
      return null;
    }
    return current;
  }

  Future<void> downloadRequired() async {
    if (loading || batching) return;
    final manual = selection != null;
    final entries = selection?.values.toList() ?? requiredDatasets().needed;
    if (entries.isEmpty) return;
    FocusScope.of(context).unfocus();
    final route = ModalRoute.of(context);
    final client = widget.client;
    final settings = client.settings;
    final session = client.diagnosticSession;
    final selected = client.selected;
    final server = client.profiles.elementAtOrNull(selected)?.fingerprint;
    final rules = jsonEncode(settings['rules']);
    final profile = settings['routeProfile'];
    final mode = settings['routeMode'];
    bool canContinue() =>
        mounted &&
        !stop &&
        route?.isCurrent == true &&
        client == widget.client &&
        session == client.diagnosticSession &&
        selected == client.selected &&
        server == client.profiles.elementAtOrNull(selected)?.fingerprint &&
        profile == client.settings['routeProfile'] &&
        mode == client.settings['routeMode'] &&
        rules == jsonEncode(client.settings['rules']);

    final total = entries.fold<int>(0, (sum, e) => sum + e.size);
    final items = entries
        .map((e) {
          final action = manual ? ' · ${downloadLabel(e)}' : '';
          return '${e.title}$action · ${e.size} байт';
        })
        .join('\n');
    final scope = manual
        ? 'Правила, режим и подключение не изменятся.'
        : 'Профиль «$profile». Режим и подключение не изменятся.';
    batching = true;
    stop = false;
    final accepted = await confirmRouteAction(
      context,
      manual ? 'Скачать выбранные наборы?' : 'Скачать наборы для правил?',
      '$scope\n\n'
          '$items\nВсего — $total байт.\n\n'
          'Источник — raw.githubusercontent.com/MetaCubeX/meta-rules-dat. '
          'Служба проверит SHA-256 каждого набора.',
      'Скачать наборы',
    );
    if (!mounted) return;
    if (!accepted || loading) {
      batching = false;
      return;
    }
    setState(() {
      selection = null;
      loading = true;
      error = null;
      results.clear();
    });
    try {
      for (final entry in entries) {
        if (!mounted) return;
        if (!canContinue()) {
          results.add(
            stop
                ? 'Загрузка остановлена.'
                : 'Профиль или подключение изменились. Загрузка остановлена.',
          );
          break;
        }
        // Each installation replaces the inventory. Only use the exact
        // revision whose size and name the user approved.
        final current = _approvedEntry(client, entry, checkIssue: manual);
        if (current == null) {
          results.add('${entry.title} — пропущен. Каталог изменился.');
          continue;
        }
        setState(() => results.add('${entry.title} — скачивание…'));
        try {
          await client.refreshRouteCatalog(install: entry.id);
          results.last = '${entry.title} — установлен и проверен.';
        } on FormatException catch (e) {
          results.last = '${entry.title} — ${e.message}';
          // Android rechecks files after a failed installation itself.
          if (canContinue() && !client.androidVpn && client.datasets.isEmpty) {
            try {
              await client.refreshRouteCatalog();
            } on FormatException catch (e) {
              error = e.message;
              break;
            }
          }
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
          batching = false;
        });
      }
    }
  }

  ({List<RouteDataset> needed, Map<String, List<int>> unavailable})
  requiredDatasets() {
    final catalog = widget.client.datasets;
    final rows = widget.client.settings['rules'];
    final ids = <String, List<int>>{};
    if (rows is List) {
      for (final (index, row) in rows.indexed) {
        if (row is Map &&
            (row['type'] == 'geoip' || row['type'] == 'geosite')) {
          final id = "${row['type']}:${row['value']}";
          (ids[id] ??= []).add(index + 1);
        }
      }
    }
    final needed = <RouteDataset>[];
    for (final entry in catalog) {
      if (entry.installed || entry.canInstall) {
        final requiredBy = ids.remove(entry.id);
        if (requiredBy != null && !entry.installed) needed.add(entry);
      }
    }
    return (needed: needed, unavailable: ids);
  }

  List<Widget> requiredActions() {
    final (:needed, :unavailable) = requiredDatasets();
    final pending = {
      for (final entry in widget.client.datasets)
        if (widget.importIds.contains(entry.id) &&
            !entry.installed &&
            entry.canInstall)
          entry.id: entry,
    };
    return [
      if (pending.isNotEmpty && !loading && error == null)
        FilledButton(
          onPressed: () => setState(() => selection = pending),
          child: Text('Выбрать для импорта (${pending.length})'),
        ),
      if (loading && batching)
        OutlinedButton(
          onPressed: stop ? null : () => setState(() => stop = true),
          child: Text(
            stop
                ? (importing
                      ? 'Завершаем установку набора…'
                      : 'Завершаем текущую загрузку…')
                : 'Остановить после текущего набора',
          ),
        )
      else if (needed.isNotEmpty) ...[
        if (widget.client.settings['routeMode'] != 'rules')
          const Text('Правила выключены. Наборы можно скачать заранее.'),
        FilledButton(
          onPressed: loading ? null : downloadRequired,
          child: Text('Скачать для правил (${needed.length})'),
        ),
      ],
      if (!loading &&
          widget.client.datasets.isNotEmpty &&
          unavailable.isNotEmpty) ...[
        Text('Недоступны для загрузки: ${unavailable.keys.join(', ')}'),
        for (final entry in unavailable.entries)
          Text('Правила №${entry.value.join(', №')} · ${entry.key}'),
      ],
      for (final result in results) Text(result),
    ];
  }

  Widget filters() => Row(
    children: [
      Expanded(
        child: TextField(
          controller: search,
          textInputAction: TextInputAction.search,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: 'Поиск геобаз',
            hintText: 'ru, steam, GeoIP',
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
      PopupMenuButton<_Status>(
        tooltip: 'Фильтр по состоянию',
        icon: Icon(
          status == _Status.all ? Icons.filter_list : Icons.filter_alt,
        ),
        onSelected: (value) => setState(() => status = value),
        itemBuilder: (_) => [
          for (final option in _Status.values)
            CheckedPopupMenuItem(
              value: option,
              checked: option == status,
              child: Text(option.label),
            ),
        ],
      ),
    ],
  );

  // Keep the result count out of the search field's accessibility node.
  // Android drops that combined label when the field is empty.
  Widget _matchCount(int shown, int total) => Semantics(
    container: true,
    liveRegion: true,
    child: Text('${status.label} · найдено $shown из $total'),
  );

  String downloadLabel(RouteDataset entry) => entry.updateAvailable
      ? 'Обновить'
      : entry.issue == DatasetIssue.integrity
      ? 'Скачать заново'
      : 'Скачать';

  Widget choice(RouteDataset entry, Map<String, RouteDataset> chosen) =>
      CheckboxListTile(
        key: ValueKey(entry.id),
        contentPadding: EdgeInsets.zero,
        title: Text(entry.title),
        subtitle: Text('${downloadLabel(entry)} · ${entry.size} байт'),
        value: chosen.containsKey(entry.id),
        onChanged: (value) => setState(() {
          if (value == true) {
            chosen[entry.id] = entry;
          } else {
            chosen.remove(entry.id);
          }
        }),
      );

  Widget dataset(RouteDataset entry) {
    final colors = Theme.of(context).colorScheme;
    final actionStyle = OutlinedButton.styleFrom(
      minimumSize: const Size.square(48),
    );
    return Card(
      key: ValueKey(entry.id),
      margin: const EdgeInsets.only(top: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            Text(entry.title, style: Theme.of(context).textTheme.titleMedium),
            Text('Правил: ${entry.count} · ${entry.size} байт'),
            if (entry.issue case final issue?)
              Text(issue.message, style: TextStyle(color: colors.error)),
            if (entry.installed && !entry.updateAvailable)
              Text(
                'Установлен и проверен',
                style: TextStyle(color: colors.primary),
              )
            else if (entry.canInstall)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    style: actionStyle,
                    onPressed: loading ? null : () => load(entry),
                    icon: const Icon(Icons.download),
                    label: Text(downloadLabel(entry)),
                  ),
                  OutlinedButton.icon(
                    style: actionStyle,
                    onPressed: loading ? null : () => installFile(entry),
                    icon: const Icon(Icons.folder_open),
                    label: const Text('Из файла'),
                  ),
                ],
              ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Версия и SHA-256'),
              children: [
                if (entry.updateAvailable)
                  SelectableText(
                    'Установлено\n${entry.installedVersion}\n${entry.installedSha256}\nДоступное обновление',
                  ),
                SelectableText(
                  '${entry.version}\n\n${entry.sha256}',
                  style: const TextStyle(fontFamily: 'ArenaMono', fontSize: 12),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> changeVersion(
    GeoRevisionPlan? plan, {
    bool fromFile = false,
  }) async {
    if (loading || batching) return;
    FocusScope.of(context).unfocus();
    final route = ModalRoute.of(context);
    final client = widget.client;
    final session = client.diagnosticSession;
    final entries = client.datasets;
    final target = client.geoRevision.alternative;
    final count = entries.where((row) => row.installed).length;
    final applying = plan != null;
    Future<bool> confirmVersion() => applying
        ? confirmRouteAction(
            context,
            'Сменить версию геобаз?',
            '${target.label}. Проверено наборов — $count.\n\n'
                'Новые списки адресов и доменов будут действовать во всех профилях, включая одобренные правила подписок. '
                'Например, при прямом маршруте geoip:ru дополнительные адреса могут пойти в обход VPN. '
                'Изменится и список блокируемых рекламных доменов.\n\n'
                'Сами правила и режим сохранятся. Выбор действует со следующего подключения.',
            'Применить версию',
          )
        : confirmRouteAction(
            context,
            'Подготовить другую версию?',
            '${target.label}. Установленных наборов — $count.\n\n'
                'Velum скачает недостающие файлы для этих наборов с '
                'raw.githubusercontent.com/MetaCubeX/meta-rules-dat и проверит SHA-256. '
                'Текущая версия останется активной до отдельного подтверждения.',
            'Подготовить',
          );

    final operation = Object();
    Uint8List? bytes;
    if (fromFile) {
      // The Android system picker pauses the app. Track the picker separately
      // until it returns, then cancel on any further background transition.
      setState(() {
        _fileImport = operation;
        loading = true;
      });
      try {
        bytes = await pickGeoFile(android: client.androidVpn);
        if (_fileImport != operation) return;
      } on FormatException catch (e) {
        if (mounted && _fileImport == operation) error = e.message;
      } finally {
        if (mounted && _fileImport == operation) {
          _fileImport = null;
          setState(() => loading = false);
        }
      }
      if (bytes == null) return;
    }
    if (!mounted ||
        widget.client != client ||
        route?.isCurrent != true ||
        client.diagnosticSession != session ||
        !identical(entries, client.datasets)) {
      return;
    }
    _versionOperation = operation;
    bool current() =>
        mounted &&
        _versionOperation == operation &&
        widget.client == client &&
        route?.isCurrent == true &&
        client.diagnosticSession == session &&
        identical(entries, client.datasets) &&
        !stop;

    stop = false;
    final accepted = fromFile || await confirmVersion();
    if (!accepted || !current() || loading || batching) {
      if (_versionOperation == operation) _versionOperation = null;
      return;
    }
    setState(() {
      loading = true;
      batching = !applying;
      importing = fromFile;
      results.clear();
      error = null;
    });
    try {
      if (applying) {
        await client.activateGeoRevision(plan, current: current);
      } else {
        Future<bool> confirmFiles(List<String> titles) {
          if (!mounted || !current()) return Future.value(false);
          final summary = titles.isEmpty
              ? 'Все выбранные файлы уже проверены.'
              : 'Проверены размер и SHA-256. Установим из файла следующие наборы\n${titles.join('\n')}';
          return confirmRouteAction(
            context,
            'Подготовить из файла?',
            '${target.label}. $summary\n\n'
                'Подготовка пройдёт без скачивания. Текущая версия останется активной до отдельного подтверждения.',
            'Подготовить',
          );
        }

        final remaining = await client.prepareGeoRevision(
          current: current,
          offline: bytes == null ? null : (bytes: bytes, confirm: confirmFiles),
          progress: (id) => setState(() {
            results
              ..clear()
              ..add(
                fromFile
                    ? 'Установка из файла · $id'
                    : 'Загрузка и проверка · $id',
              );
          }),
        );
        if (!mounted || _versionOperation != operation || remaining == null) {
          return;
        }
        if (remaining > 0) {
          results
            ..clear()
            ..add(
              'Осталось подготовить наборов — $remaining. Выберите следующий файл.',
            );
          return;
        }
      }
      if (!mounted || _versionOperation != operation) return;
      results
        ..clear()
        ..add(
          applying
              ? 'Выбрана версия «${target.label}».'
              : 'Подготовлено наборов — $count. Текущая версия сохранена.',
        );
    } on FormatException catch (e) {
      if (mounted && _versionOperation == operation) {
        results.clear();
        error = stop ? 'Подготовка остановлена.' : e.message;
      }
    } finally {
      if (mounted && _versionOperation == operation) {
        _versionOperation = null;
        setState(() => loading = batching = importing = false);
      }
    }
  }

  Widget revisionControl() {
    final client = widget.client;
    final active = client.geoRevision;
    final plan = client.preparedGeo;
    final disconnect = plan != null && client.state != 'disconnected';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Версия геобаз · ${active.label}'),
        OutlinedButton(
          onPressed: loading || client.busy || disconnect
              ? null
              : () => changeVersion(plan),
          child: Text(
            plan != null
                ? 'Выбрать «${plan.target.label}»'
                : active == GeoRevision.standard
                ? 'Подготовить обновление'
                : 'Подготовить возврат к стандартной версии',
            textAlign: TextAlign.center,
          ),
        ),
        if (plan == null && client.datasets.any((row) => row.installed))
          OutlinedButton(
            onPressed: loading || client.busy
                ? null
                : () => changeVersion(null, fromFile: true),
            child: const Text('Подготовить из файла'),
          ),
        if (disconnect) const Text('Для смены версии отключите VPN.'),
      ],
    );
  }

  Widget autoUpdate() => SwitchListTile.adaptive(
    contentPadding: EdgeInsets.zero,
    title: const Text('Автообновление геобаз'),
    subtitle: const Text('Раз в сутки в пределах выбранной версии.'),
    value: widget.client.settings['geoAutoUpdate'] == true,
    onChanged: loading
        ? null
        : (enabled) async {
            try {
              await widget.client.saveSettings({'geoAutoUpdate': enabled});
              if (enabled) {
                await widget.client.checkGeoUpdates();
              }
            } catch (_) {
              if (mounted) {
                setState(() => error = 'Не удалось сохранить настройку.');
              }
            }
          },
  );

  bool get _readyToResume {
    final client = widget.client;
    if (loading ||
        error != null ||
        client.busy ||
        client.running ||
        client.connecting ||
        client.disconnecting) {
      return false;
    }
    return {
      for (final entry in client.datasets)
        if (entry.installed) entry.id,
    }.containsAll(widget.importIds);
  }

  Widget? _resumeImportBar() {
    if (widget.importIds.isEmpty) return null;
    return ListenableBuilder(
      listenable: widget.client,
      builder: (context, _) {
        if (!_readyToResume) return const SizedBox.shrink();
        return SafeArea(
          minimum: const EdgeInsets.all(12),
          child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size.square(48)),
            onPressed: () {
              if (_readyToResume && ModalRoute.isCurrentOf(context) == true) {
                Navigator.pop(context, true);
              }
            },
            child: const Text('Продолжить импорт профиля'),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Геобазы'),
      actions: [
        SizedBox.square(
          dimension: 48,
          child: IconButton(
            tooltip: 'Импорт геобаз из файла',
            onPressed: loading ? null : importFiles,
            icon: const Icon(Icons.file_open_outlined),
          ),
        ),
        SizedBox.square(
          dimension: 48,
          child: IconButton(
            tooltip: selection == null ? 'Выбрать наборы' : 'Отменить выбор',
            onPressed: loading
                ? null
                : () => setState(() {
                    selection = selection == null ? {} : null;
                  }),
            icon: Icon(selection == null ? Icons.checklist : Icons.close),
          ),
        ),
        if (selection == null)
          IconButton(
            tooltip: 'Обновить список',
            onPressed: loading ? null : () => load(),
            icon: const Icon(Icons.refresh),
          ),
      ],
    ),
    bottomNavigationBar: selection == null
        ? _resumeImportBar()
        : SafeArea(
            minimum: const EdgeInsets.all(12),
            child: FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.square(48)),
              onPressed: loading || selection!.isEmpty
                  ? null
                  : downloadRequired,
              child: Text('Скачать выбранные (${selection!.length})'),
            ),
          ),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListenableBuilder(
            listenable: widget.client,
            builder: (context, _) {
              final compact = MediaQuery.sizeOf(context).width < 600;
              final chosen = selection;
              final catalog = chosen == null
                  ? widget.client.datasets
                  : widget.client.datasets.where((e) => e.canInstall).toList();
              final query = search.text.trim().toLowerCase();
              final entries = [
                for (final entry in catalog)
                  if (status.matches(entry) &&
                      (entry.id.contains(query) ||
                          entry.title.toLowerCase().contains(query)))
                    entry,
              ];
              return ListView.builder(
                key: ValueKey(chosen != null),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                itemCount: entries.length + 1,
                itemBuilder: (context, index) {
                  if (index > 0) {
                    final entry = entries[index - 1];
                    return chosen == null
                        ? dataset(entry)
                        : choice(entry, chosen);
                  }
                  if (chosen != null) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 10,
                      children: [
                        filters(),
                        if (catalog.isEmpty)
                          const Text('Нет наборов для загрузки.')
                        else
                          _matchCount(entries.length, catalog.length),
                      ],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10,
                    children: [
                      const Text('Наборы GeoIP и GeoSite'),
                      if (catalog.isNotEmpty &&
                          catalog.first.version ==
                              widget.client.geoRevision.version)
                        revisionControl(),
                      if (compact) ...[
                        FilledButton.tonal(
                          onPressed: loading ? null : importFiles,
                          child: const Text(
                            'Импорт из файла',
                            textAlign: TextAlign.center,
                          ),
                        ),
                        const Text(
                          'Офлайн-установка одного набора или проверенного пакета.',
                        ),
                      ],
                      if (!compact) autoUpdate(),
                      if (widget.client.geoUpdateError.isNotEmpty)
                        Text(
                          widget.client.geoUpdateError,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ExpansionTile(
                        title: Text(
                          compact
                              ? 'Обновления и хранение'
                              : 'Источник и хранение',
                        ),
                        children: [
                          if (compact) autoUpdate(),
                          const Text(
                            'Наборы MetaCubeX/meta-rules-dat загружаются по запросу или при включённом автообновлении. Обновления применяются при следующем подключении. Версии и SHA-256 закреплены в каждой сборке Velum. Смена версии требует отдельного подтверждения.',
                          ),
                          if (!widget.client.androidVpn)
                            const Text(
                              'Служба Windows и старые службы Linux хранят наборы до перезапуска. В консоли и новой службе systemd наборы сохраняются.',
                            ),
                          const Text(
                            'Повреждённые наборы можно скачать заново. Если доступ к файлу небезопасен, служба оставит его без изменений.',
                          ),
                        ],
                      ),
                      if (loading) const LinearProgressIndicator(),
                      ...requiredActions(),
                      if (error != null)
                        Text(
                          error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        )
                      else if (!loading && catalog.isEmpty)
                        const Text('Нет доступных наборов. Обновите список.'),
                      if (catalog.length > 1 ||
                          search.text.isNotEmpty ||
                          status != _Status.all)
                        filters(),
                      if (catalog.isNotEmpty &&
                          (query.isNotEmpty || status != _Status.all))
                        _matchCount(entries.length, catalog.length),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    ),
  );
}

class _ConfirmFiles extends StatelessWidget {
  const _ConfirmFiles(this.entries, this.skipped);
  final List<RouteDataset> entries;
  final int skipped;

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.all(12),
    scrollable: true,
    title: const Text('Установить наборы из файла?'),
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        const Text(
          'Размеры и SHA-256 совпали с каталогом. Правила и режим VPN сохранятся.',
        ),
        if (skipped > 0)
          Text('Уже установлено — $skipped. Эти наборы пропустим.'),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: Text('Наборы к установке — ${entries.length}'),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final entry in entries)
              Text(
                entry.updateAvailable
                    ? '${entry.title} — обновление'
                    : entry.title,
              ),
          ],
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('Отмена'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, true),
        child: Text('Установить (${entries.length})'),
      ),
    ],
  );
}

class _FileDialog extends StatefulWidget {
  const _FileDialog(this.entry);
  final RouteDataset entry;

  @override
  State<_FileDialog> createState() => _FileDialogState();
}

class _FileDialogState extends State<_FileDialog> {
  String? feedback;

  Future<void> copyAddress() async {
    final entry = widget.entry;
    final url = Uri.https(
      'raw.githubusercontent.com',
      '/MetaCubeX/meta-rules-dat/${entry.version}/geo/${entry.type}/${entry.name}.json',
    );
    try {
      await Clipboard.setData(ClipboardData(text: url.toString()));
      if (mounted) setState(() => feedback = 'Адрес скопирован');
    } catch (_) {
      if (mounted) setState(() => feedback = 'Не удалось скопировать адрес');
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      constraints: const BoxConstraints(maxWidth: 520),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Text(entry.title, style: Theme.of(context).textTheme.titleLarge),
            Text(
              'Выберите оригинальный файл ${entry.name}.json '
              '(${entry.size} байт) из MetaCubeX/meta-rules-dat. '
              'Подойдёт только версия из каталога Velum. '
              'Перед установкой Velum сверит размер и SHA-256.',
            ),
            TextButton(
              onPressed: copyAddress,
              child: const Text('Скопировать адрес файла'),
            ),
            if (feedback != null)
              Semantics(liveRegion: true, child: Text(feedback!)),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Выбрать JSON'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
          ],
        ),
      ),
    );
  }
}
