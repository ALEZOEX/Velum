import 'package:flutter/material.dart';

import 'client.dart';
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
  const RouteCatalogPage({super.key, required this.client});
  final VelumClient client;

  @override
  State<RouteCatalogPage> createState() => _RouteCatalogPageState();
}

class _RouteCatalogPageState extends State<RouteCatalogPage> {
  final search = TextEditingController();
  var status = _Status.all;
  bool loading = false;
  String? error;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  Future<void> load([RouteDataset? entry]) async {
    if (loading) return;
    if (entry != null) {
      FocusScope.of(context).unfocus();
      final accepted = await confirmRouteAction(
        context,
        'Скачать ${entry.title}?',
        'Источник — raw.githubusercontent.com/MetaCubeX/meta-rules-dat.\nОбъём — ${entry.size} байт. Служба проверит SHA-256 перед установкой.',
        'Скачать',
      );
      if (!mounted || !accepted || loading) return;
    }
    setState(() {
      loading = true;
      error = null;
    });
    try {
      await widget.client.refreshRouteCatalog(install: entry?.id);
    } on FormatException catch (e) {
      error = e.message;
    } finally {
      if (mounted) setState(() => loading = false);
    }
    if (mounted && entry != null && ModalRoute.isCurrentOf(context) == true) {
      final result = error ?? 'Набор установлен и проверен.';
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('${entry.title} — $result')));
    }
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

  Widget dataset(RouteDataset entry) {
    final colors = Theme.of(context).colorScheme;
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
            if (entry.issue case final issue?)
              Text(issue.message, style: TextStyle(color: colors.error)),
            if (entry.installed && !entry.updateAvailable)
              Text(
                'Установлен и проверен',
                style: TextStyle(color: colors.primary),
              )
            else if (entry.canInstall)
              OutlinedButton.icon(
                onPressed: loading ? null : () => load(entry),
                icon: const Icon(Icons.download),
                label: Text(
                  entry.updateAvailable
                      ? 'Обновить'
                      : entry.issue == DatasetIssue.integrity
                      ? 'Скачать заново'
                      : 'Скачать',
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Геобазы'),
      actions: [
        IconButton(
          tooltip: 'Обновить список',
          onPressed: loading ? null : () => load(),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListenableBuilder(
            listenable: widget.client,
            builder: (context, _) {
              final catalog = widget.client.datasets;
              final query = search.text.trim().toLowerCase();
              final entries = [
                for (final entry in catalog)
                  if (status.matches(entry) &&
                      (entry.id.contains(query) ||
                          entry.title.toLowerCase().contains(query)))
                    entry,
              ];
              return ListView.builder(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                itemCount: entries.length + 1,
                itemBuilder: (context, index) {
                  if (index > 0) return dataset(entries[index - 1]);
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10,
                    children: [
                      const Text('Наборы GeoIP и GeoSite'),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Автообновление геобаз'),
                        subtitle: const Text(
                          'Раз в сутки для установленных наборов.',
                        ),
                        value: widget.client.settings['geoAutoUpdate'] == true,
                        onChanged: loading
                            ? null
                            : (enabled) async {
                                try {
                                  await widget.client.saveSettings({
                                    'geoAutoUpdate': enabled,
                                  });
                                  if (enabled) {
                                    await widget.client.checkGeoUpdates();
                                  }
                                } catch (_) {
                                  if (mounted) {
                                    setState(
                                      () => error =
                                          'Не удалось сохранить настройку.',
                                    );
                                  }
                                }
                              },
                      ),
                      if (widget.client.geoUpdateError.isNotEmpty)
                        Text(
                          widget.client.geoUpdateError,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ExpansionTile(
                        title: const Text('Источник и хранение'),
                        children: [
                          const Text(
                            'Наборы MetaCubeX/meta-rules-dat загружаются по запросу или при включённом автообновлении. Обновления применяются при следующем подключении. Версии и SHA-256 закреплены в каждой сборке Velum. Обновляйте приложение для получения новых версий.',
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
                        Text(
                          '${status.label} · найдено ${entries.length} из ${catalog.length}',
                        ),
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
