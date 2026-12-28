import 'package:flutter/material.dart';

import 'client.dart';
import 'route_rules.dart';

final _dataset = RegExp(r'^(geoip|geosite):[a-z][a-z0-9_-]{0,31}$');

String _ruleLabel(Object? kind) {
  if (kind == 'final') return 'По умолчанию';
  if (kind is String && _dataset.hasMatch(kind)) return kind;
  return routeTypes[kind] ?? 'Тип правила неизвестен';
}

/// The core may know the outbound even when it cannot identify the rule.
class _RouteSummary {
  int direct = 0;
  int proxy = 0;
  int unknown = 0;
  int get total => direct + proxy + unknown;
  final groups = <(String, String), int>{};
  final changes = <String>[];

  _RouteSummary(List<Map<String, dynamic>> rows, _RouteSummary? previous) {
    for (final row in rows) {
      final count = row['count'];
      // Reject malformed or overflowing totals instead of showing a partial sum.
      if (count is! int || count < 1 || total + count < 1) {
        throw const FormatException();
      }
      final String path;
      switch (row['action']) {
        case 'direct':
          direct += count;
          path = routeActions['direct']!;
        case 'proxy':
          proxy += count;
          path = routeActions['proxy']!;
        default:
          unknown += count;
          path = 'Путь не определён';
      }
      final group = (_ruleLabel(row['kind']), path);
      groups[group] = (groups[group] ?? 0) + count;
    }
    if (previous == null) return;
    for (final group in {...groups.keys, ...previous.groups.keys}) {
      final delta = (groups[group] ?? 0) - (previous.groups[group] ?? 0);
      if (delta == 0) continue;
      changes.add(
        '${group.$1} · ${group.$2} · ${delta > 0 ? '+' : '−'}${delta.abs()}',
      );
    }
    if (changes.isEmpty) {
      changes.add('Число соединений в каждой группе прежнее.');
    }
  }
}

/// Aggregate snapshots only. No raw core metadata, endpoints or process paths.
class LiveRoutes extends StatefulWidget {
  const LiveRoutes({super.key, required this.client});
  final VelumClient client;

  @override
  State<LiveRoutes> createState() => _LiveRoutesState();
}

class _LiveRoutesState extends State<LiveRoutes> {
  (int, int)? _session;
  Future<_RouteSummary?>? _data;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(LiveRoutes oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.client == oldWidget.client) return;
    oldWidget.client.removeListener(_checkSession);
    _attach();
  }

  void _attach() {
    widget.client.addListener(_checkSession);
    _session = widget.client.liveRouteSession;
    _data = _session == null ? null : _load();
  }

  void _checkSession() {
    final session = widget.client.liveRouteSession;
    if (_session == session) return;
    // Invalidate even a completed snapshot. New requests are always manual.
    setState(() {
      _session = session;
      _data = null;
    });
  }

  @override
  void dispose() {
    widget.client.removeListener(_checkSession);
    super.dispose();
  }

  Future<_RouteSummary?> _load([_RouteSummary? previous]) async {
    try {
      return _RouteSummary(await widget.client.liveRoutes(), previous);
    } catch (_) {
      // Service errors can contain private metadata. Never display them.
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = _data;
    return FutureBuilder<_RouteSummary?>(
      future: data,
      builder: (context, snapshot) {
        final loading = snapshot.connectionState == ConnectionState.waiting;
        final summary = snapshot.data;
        return AlertDialog(
          scrollable: true,
          title: const Text('Активные маршруты'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Открытые соединения по данным ядра на момент запроса. Заблокированные и завершённые соединения сюда не входят.',
              ),
              const SizedBox(height: 16),
              if (_session == null)
                const Text('Для просмотра маршрутов подключитесь к VPN.')
              else if (data == null)
                const Text('Подключение изменилось. Обновите список.')
              else if (loading)
                const LinearProgressIndicator()
              else if (summary == null)
                const Text('Проверьте подключение и версию службы.')
              else if (summary.total == 0)
                const Text('Сейчас нет открытых соединений.')
              else ...[
                Text('Всего соединений · ${summary.total}'),
                Wrap(
                  spacing: 16,
                  runSpacing: 4,
                  children: [
                    Text('Напрямую · ${summary.direct}'),
                    Text('Через прокси · ${summary.proxy}'),
                    Text('Путь не определён · ${summary.unknown}'),
                  ],
                ),
                if (summary.unknown > 0)
                  const Text(
                    'Ядро не смогло однозначно определить путь этих соединений.',
                  ),
                const SizedBox(height: 16),
                const Text('По типу правила'),
                for (final entry in summary.groups.entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '${entry.key.$1} · ${entry.key.$2} · ${entry.value}',
                    ),
                  ),
              ],
              if (!loading && data != null && summary != null) ...[
                const SizedBox(height: 16),
                if (summary.changes.isEmpty)
                  const Text(
                    'Откройте нужное приложение и нажмите «Обновить», чтобы сравнить число соединений.',
                  )
                else ...[
                  const Text('Изменение числа соединений с прошлого снимка'),
                  for (final change in summary.changes) Text(change),
                ],
                const Text(
                  'Фоновый трафик тоже влияет на счётчики. Определить приложение по ним нельзя.',
                ),
                ListenableBuilder(
                  listenable: widget.client,
                  builder: (context, _) {
                    final client = widget.client;
                    final active = client.status['activeProfile'];
                    if (active is! String ||
                        active.isEmpty ||
                        client.selected < 0 ||
                        client.selected >= client.profiles.length ||
                        client.activeProfileMismatch) {
                      return const Text(
                        'Не удалось подтвердить, что действуют правила выбранного профиля. Снимок показывает соединения текущего сеанса.',
                      );
                    }
                    if (!client.androidVpn && client.usingSubscriptionRouting) {
                      return const Text(
                        'Действуют правила подписки. По группе соединений нельзя определить конкретное правило.',
                      );
                    }
                    return const Text(
                      'Снимок показывает открытые соединения. «Симуляция» даёт прогноз по локальным правилам без чтения баз GeoSite и GeoIP.',
                    );
                  },
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: loading || _session == null
                  ? null
                  : () {
                      // Two taps can arrive before the next build disables the button.
                      if (!mounted || data != _data || _session == null) return;
                      setState(() {
                        // FutureBuilder retains old data after a session reset.
                        _data = _load(data == null ? null : summary);
                      });
                    },
              child: const Text('Обновить'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Закрыть'),
            ),
          ],
        );
      },
    );
  }
}
