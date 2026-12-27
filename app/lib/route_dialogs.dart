import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'process_picker.dart';
import 'profile_qr_dialog.dart';
import 'route_exchange.dart';
import 'route_profiles.dart';
import 'route_preset.dart';
import 'route_rules.dart';

Widget _field(
  String label, {
  required ValueChanged<String> change,
  String initial = '',
  String? hint,
  int lines = 1,
}) => TextFormField(
  key: ValueKey(label),
  initialValue: initial,
  decoration: InputDecoration(
    labelText: label,
    hintText: hint,
    floatingLabelBehavior: FloatingLabelBehavior.always,
  ),
  autocorrect: false,
  enableSuggestions: false,
  minLines: lines,
  maxLines: lines == 1 ? 1 : 7,
  onChanged: change,
);

Widget _select(
  String label,
  Map<String, String> options,
  String? value,
  ValueChanged<String> change,
) => DropdownButtonFormField<String>(
  key: ValueKey((label, value)),
  isExpanded: true,
  itemHeight: null,
  initialValue: value,
  decoration: InputDecoration(labelText: label),
  items: [
    for (final e in options.entries)
      DropdownMenuItem(
        value: e.key,
        child: Text(e.value, overflow: TextOverflow.ellipsis, maxLines: 2),
      ),
  ],
  onChanged: (v) {
    if (v != null) change(v);
  },
);

// Keep the actions scrollable together with the fields on landscape phones
// with an open keyboard. Only validated values are returned to the editor.
class _FormDialog extends StatelessWidget {
  const _FormDialog(this.title, this.fields, this.action, this.submit);
  final String title, action;
  final List<Widget> fields;
  final VoidCallback? submit;

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(12),
    constraints: const BoxConstraints(maxWidth: 520),
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          ...fields,
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Отмена'),
              ),
              FilledButton(onPressed: submit, child: Text(action)),
            ],
          ),
        ],
      ),
    ),
  );
}

Widget _error(BuildContext context, String message) =>
    Text(message, style: TextStyle(color: Theme.of(context).colorScheme.error));

// A picker result identifies one literal file even if its name looks like a list.
final _windowsProcessList = RegExp(
  r'\.exe[,\s]+.+\.exe$',
  caseSensitive: false,
);

Future<RouteRule?> editRouteRule(
  BuildContext context,
  VelumClient client, {
  RouteRule? existing,
  Future<String?> Function({required bool windows}) chooseFile =
      selectProcessFile,
}) {
  final windows = client.usesWindowsService;
  var picking = false;
  var revision = 0;
  var fieldKey = 0;
  bool fromPicker = false;
  var type = existing?['type'] ?? 'domain';
  var value = existing?['value'] ?? '';
  var action = existing?['action'] ?? 'direct';
  String? error;
  if (!routeTypes.containsKey(type) ||
      (client.androidVpn && type == 'process')) {
    error = 'Тип правила недоступен. Выберите другое условие.';
    type = 'domain';
    value = '';
  }
  Widget dialog(BuildContext context, Widget? child) {
    return StatefulBuilder(
      builder: (context, refresh) {
        final catalog = client.routeCatalog;
        final types = {...routeTypes};
        if (client.androidVpn) types.remove('process');
        const geoTypes = {'geoip', 'geosite'};
        for (final key in geoTypes) {
          if (key != type && catalog[key]?.isNotEmpty != true) {
            types.remove(key);
          }
        }
        final geo = geoTypes.contains(type);
        final installed = catalog[type] ?? const <String>{};
        final Iterable<String>? options = geo
            ? installed
            : type == 'protocol'
            ? routeProtocols
            : null;
        final needsSelection = geo && !installed.contains(value);
        final missing =
            needsSelection && (value.isNotEmpty || installed.isEmpty);

        Future<void> pickProcess() async {
          final before = revision;
          refresh(() => picking = true);
          String? selected;
          String? failure;
          try {
            final path = await chooseFile(windows: windows);
            if (path != null) {
              selected = windows
                  ? windowsProcessName(path)
                  : await linuxProcessPath(path);
            }
          } catch (_) {
            failure = windows
                ? 'Не удалось выбрать приложение. Выберите локальный файл .exe.'
                : 'Не удалось выбрать приложение. Выберите доступный исполняемый файл ELF.';
          }
          if (!context.mounted) return;
          refresh(() {
            picking = false;
            if (before != revision || type != 'process') return;
            if (selected != null) {
              value = selected;
              fieldKey++;
              fromPicker = true;
              error = null;
            } else if (failure != null) {
              error = failure;
            }
          });
        }

        final hints = {
          'domain': 'example.org',
          'domainExact': 'api.example.org',
          'ip': '192.0.2.1',
          'cidr': '192.0.2.0/24',
          'port': '443 или 1000-1100',
          'process': windows ? 'Пример.exe' : 'Имя или путь Linux',
        };
        return _FormDialog(
          existing == null ? 'Новое правило' : 'Изменить правило',
          [
            _select(
              'Условие',
              types,
              type,
              (v) => refresh(() {
                if (type == v) return;
                revision++;
                fromPicker = false;
                type = v;
                value = '';
                error = null;
              }),
            ),
            if (options != null)
              _select(
                'Значение',
                {for (final option in options) option: option},
                options.contains(value) ? value : null,
                (v) => refresh(() {
                  value = v;
                  error = null;
                }),
              )
            else
              KeyedSubtree(
                key: ValueKey(fieldKey),
                child: _field(
                  routeTypes[type]!,
                  initial: value,
                  hint: hints[type],
                  change: (v) {
                    revision++;
                    fromPicker = false;
                    value = v;
                  },
                ),
              ),
            if (type == 'process' && (windows || Platform.isLinux))
              OutlinedButton.icon(
                onPressed: picking ? null : pickProcess,
                icon: const Icon(Icons.folder_open),
                label: const Text('Выбрать приложение'),
              ),
            _select(
              'Действие',
              routeActions,
              action,
              (v) => refresh(() => action = v),
            ),
            if (type == 'domainExact')
              const Text(
                'Только указанное имя. Поддомены и соседние узлы продолжат проверяться по остальным правилам.',
              ),
            if (type == 'protocol')
              const Text(
                'TCP и UDP сопоставляются по транспорту. Остальные протоколы ядро определяет по трафику. DNS перехватывается раньше правил.',
              ),
            if (type == 'process')
              Text(
                windows
                    ? 'Правило действует на все файлы .exe с тем же именем в любых папках. Учитывается регистр. Для каждого помощника создайте отдельное правило.'
                    : 'Введите имя процесса или абсолютный путь. При выборе файла ELF сохранится полный путь с раскрытыми символьными ссылками.',
              ),
            if (missing)
              _error(
                context,
                value.isEmpty
                    ? 'Нет установленных наборов ${routeTypes[type]}.'
                    : 'Установите проверенный набор ${routeTypes[type]} «$value».',
              )
            else if (error != null)
              _error(context, error!),
          ],
          'Сохранить',
          needsSelection
              ? null
              : () {
                  if (picking) return;
                  try {
                    if (type == 'process' && windows) {
                      validateWindowsProcessName(value);
                      // A saved literal can be reopened while the application
                      // is uninstalled or its volume is unavailable.
                      final unchanged =
                          existing?['type'] == 'process' &&
                          existing?['value'] == value;
                      if (!fromPicker &&
                          !unchanged &&
                          _windowsProcessList.hasMatch(value)) {
                        throw const FormatException(
                          'Введите одно имя .exe. Если это одно приложение, выберите файл.',
                        );
                      }
                    }
                    final result = validateRouteRule(
                      {'type': type, 'action': action, 'value': value},
                      android: client.androidVpn,
                      catalog: client.routeCatalog,
                    );
                    Navigator.pop(context, result);
                  } on FormatException catch (e) {
                    refresh(() => error = e.message);
                  }
                },
        );
      },
    );
  }

  return showDialog<RouteRule>(
    context: context,
    builder: (context) =>
        ListenableBuilder(listenable: client, builder: dialog),
  );
}

Future<void> showRoutePreview(
  BuildContext context,
  VelumClient client,
  RouteProfile profile,
) {
  final values = <String, String>{};
  String? result, dns, error;
  final resultKey = GlobalKey();
  var matches = <int>[];
  String condition(int index) {
    final rule = profile.rules[index];
    return "${routeTypes[rule['type']]} · ${rule['value']}";
  }

  final enabled = profile.mode == 'rules';
  return showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) {
        void change(String key, String value) {
          values[key] = value;
          if (result != null || error != null) {
            refresh(() {
              result = null;
              matches = [];
              dns = null;
              error = null;
            });
          }
        }

        Widget protocol(String title, String key, Iterable<String> options) =>
            _select(
              title,
              {'': 'Не указан', for (final s in options) s: s},
              values[key] ?? '',
              (v) => change(key, v),
            );
        return _FormDialog(
          'Симуляция маршрута',
          [
            Text(
              'Локальный расчёт по заполненным полям. Адреса и протоколы '
              'автоматически не определяются. DNS перехватывается до правил.'
              '${enabled ? ' Решает первое совпадение.' : ' В глобальном режиме действуют только прямые исключения.'}',
            ),
            for (final (key, label, hint) in [
              ('domain', 'Домен', 'www.example.org'),
              ('ip', 'IP-адрес', '192.0.2.1'),
              ('port', 'Порт', '443'),
            ])
              _field(label, hint: hint, change: (v) => change(key, v)),
            protocol('Транспорт', 'transport', routeProtocols.take(2)),
            protocol('Протокол', 'protocol', routeProtocols.skip(2)),
            if (!client.androidVpn)
              _field(
                'Процесс',
                hint: 'Имя или путь Linux',
                change: (v) => change('process', v),
              ),
            if (result != null)
              Text(
                result!,
                key: resultKey,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            if (matches.isNotEmpty) Text(condition(matches.first)),
            if (matches.length > 1) ...[
              Text(
                'Правило №${matches.first + 1} совпало первым. '
                'Эти правила тоже подходят, но стоят ниже и не меняют маршрут.',
              ),
              for (final index in matches.skip(1).take(3))
                Text(
                  '№${index + 1} · ${condition(index)} · '
                  "${routeActions[profile.rules[index]['action']]}",
                ),
              if (matches.length > 4)
                Text('Ещё совпадений ниже · ${matches.length - 4}'),
            ],
            if (dns != null) Text(dns!),
            if (error != null) _error(context, error!),
          ],
          'Проверить',
          () {
            try {
              final confirmed = <int>[];
              final message = previewRoute(
                enabled ? profile.rules : [],
                domain: values['domain'] ?? '',
                ip: values['ip'] ?? '',
                port: values['port'] ?? '',
                protocol: values['protocol'] ?? '',
                transport: values['transport'] ?? '',
                process: values['process'] ?? '',
                exclusions: client.exclusions,
                onMatch: confirmed.add,
              );
              final domain = values['domain']?.trim() ?? '';
              final resolution = domain.isEmpty
                  ? null
                  : previewDns(enabled ? profile.rules : [], domain);
              refresh(() {
                result = message;
                matches = confirmed;
                dns = resolution;
                error = null;
              });
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (resultKey.currentContext case final target?) {
                  Scrollable.ensureVisible(target);
                }
              });
            } on FormatException catch (e) {
              refresh(() => error = e.message);
            }
          },
        );
      },
    ),
  );
}

Future<String?> routeText(
  BuildContext context,
  String title,
  String label, {
  String initial = '',
  String? info,
  int lines = 1,
  String action = 'Сохранить',
  String Function(String)? validate,
}) {
  var text = initial;
  String? error;
  return showDialog<String>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) => _FormDialog(
        title,
        [
          if (info != null) Text(info),
          _field(
            label,
            initial: initial,
            lines: lines,
            change: (v) => text = v,
          ),
          if (error != null) _error(context, error!),
        ],
        action,
        () {
          try {
            final result = validate?.call(text) ?? text;
            Navigator.pop(context, result);
          } on FormatException catch (e) {
            refresh(() => error = e.message);
          }
        },
      ),
    ),
  );
}

Future<bool> reviewExternalRules(
  BuildContext context,
  RouteProfile candidate,
  String exclusions,
  RoutingReview review,
) async {
  final source = review == RoutingReview.happ ? 'Happ' : 'INCY';
  return await showDialog<bool>(
        context: context,
        builder: (context) => _FormDialog(
          'Перенести только правила $source?',
          [
            Text(
              'Velum сохранит профиль «${candidate.name}» без активации и оставит исходный порядок правил.',
            ),
            if (review == RoutingReview.incyWithPrivateBypass)
              const Text(
                'В INCY включён прямой обход частных адресов (bypassPrivateIPs). '
                'Velum его не добавит. Без отдельного правила или исключения трафик локальной сети пойдёт через прокси.',
              ),
            if (review != RoutingReview.happ)
              const Text(
                'Перенесутся только явные IP-правила. Служебные данные профиля INCY не сохранятся.',
              ),
            Text(
              '• Оба DNS-сервера $source и записи DnsHosts не перенесутся. '
              'Velum использует свои настройки DNS. Адреса доменов и маршруты могут отличаться.\n'
              '• Ссылки на GeoIP и GeoSite и дата обновления не сохранятся. '
              'Загрузки геобаз не будет.',
            ),
            Text(
              'Если не сработают правила и исключения, трафик пойдёт через прокси. ${routeImpact(candidate, exclusions)}',
            ),
            for (final r in candidate.rules)
              Text(
                '${routeActions[r["action"]]} · ${routeTypes[r["type"]]} · ${r["value"]}',
              ),
          ],
          'Перенести только правила',
          () => Navigator.pop(context, true),
        ),
      ) ??
      false;
}

Future<bool> reviewRouteUpdate(
  BuildContext context,
  RouteProfile candidate,
  String host, {
  required bool replacing,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => _FormDialog(
        replacing ? 'Заменить «${candidate.name}»?' : 'Добавить подписку?',
        [
          Text(
            'Источник — $host. ${routeImpact(candidate, "")} Профиль останется неактивным.',
          ),
          if (replacing)
            const Text('Локальные правки в этом профиле будут заменены.'),
          if (candidate.mode == 'global')
            const Text('Глобальный режим. Правила выключены.'),
          for (final r in candidate.rules)
            Text(
              '${routeActions[r["action"]]} · ${routeTypes[r["type"]]} · ${r["value"]}',
            ),
        ],
        replacing ? 'Обновить' : 'Добавить',
        () => Navigator.pop(context, true),
      ),
    ) ??
    false;

enum RouteExportFormat { velum, happ, incy }

Future<void> exportRouteProfile(
  BuildContext context,
  RouteProfile profile, {
  RouteExportFormat format = RouteExportFormat.velum,
}) {
  // Both actions use the same snapshot. Never accept a feed URL as input.
  final (target, data) = switch (format) {
    RouteExportFormat.velum => ('Velum', profile.export()),
    RouteExportFormat.happ => ('Happ', exportHapp(profile)),
    RouteExportFormat.incy => ('INCY', exportIncy(profile)),
  };
  final json = format == RouteExportFormat.velum;
  return showDialog<void>(
    context: context,
    builder: (_) => ProfileQrDialog(
      load: () => data,
      semanticsLabel: 'QR-код маршрутизации для $target',
      prompt: (context, reveal, error) => _FormDialog(
        'Экспорт профиля',
        [
          Text(
            json
                ? 'В JSON Velum входят имя, режим и правила. Проверьте адреса и пути процессов перед передачей.'
                : 'Ссылка для $target содержит имя и правила. Проверьте адреса перед передачей. '
                      'При открытии ссылки $target может заменить одноимённый профиль, активировать его или скачать геобазы.',
          ),
          if (json && profile.rules.any((rule) => rule['type'] == 'process'))
            const Text('Android не поддерживает правила для процессов.'),
          if (json && profile.rules.any((rule) => const {'geoip', 'geosite'}.contains(rule['type'])))
            const Text('Для импорта установите нужные наборы GeoIP и GeoSite на принимающем устройстве.'),
          if (format == RouteExportFormat.happ && profile.rules.any((rule) => rule['type'] == 'domainExact'))
            const Text('Проверьте в Happ, как работают точные совпадения доменов (full:).'),
          if (error == null) ...[
            const Text(
              'Любой, кто отсканирует QR-код, сможет прочитать правила.',
            ),
            OutlinedButton.icon(
              onPressed: reveal,
              icon: const Icon(Icons.qr_code),
              label: const Text('Показать QR-код'),
            ),
          ] else
            _error(context, '$error Скопируйте ${json ? "JSON" : "ссылку"}.'),
          SelectableText(
            data,
            maxLines: 8,
            style: const TextStyle(fontFamily: 'ArenaMono', fontSize: 13),
          ),
        ],
        json ? 'Скопировать JSON' : 'Скопировать ссылку',
        () async {
          // A pointer can be released before the inactive dialog rebuilds.
          if (!context.mounted ||
              ModalRoute.isCurrentOf(context) != true ||
              WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
            return;
          }
          try {
            await Clipboard.setData(ClipboardData(text: data));
            if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
              Navigator.pop(context);
            }
          } catch (_) {
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Не удалось скопировать профиль.'),
                ),
              );
            }
          }
        },
      ),
    ),
  );
}

Future<bool> confirmRouteAction(
  BuildContext context,
  String title,
  String message,
  String action,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => _FormDialog(
        title,
        [Text(message)],
        action,
        () => Navigator.pop(context, true),
      ),
    ) ??
    false;
