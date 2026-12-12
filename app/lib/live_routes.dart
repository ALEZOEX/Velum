import 'package:flutter/material.dart';

import 'client.dart';
import 'route_rules.dart';

/// Aggregate snapshots only. No raw core metadata, endpoints or process paths.
class LiveRoutes extends StatefulWidget {
  const LiveRoutes({super.key, required this.client});
  final VelumClient client;

  @override
  State<LiveRoutes> createState() => _LiveRoutesState();
}

class _LiveRoutesState extends State<LiveRoutes> {
  late Future<List<String>> data = _load();

  Future<List<String>> _load() async {
    final rows = await widget.client.liveRoutes();
    return rows.map((row) {
      final kind = row['kind'];
      final action = row['action'];
      final count = row['count'];
      if (kind is! String || count is! int || count < 1) {
        throw const FormatException();
      }
      final label = kind == 'final'
          ? 'По умолчанию'
          : RegExp(r'^(geoip|geosite):[a-z][a-z0-9_-]{0,31}$').hasMatch(kind)
          ? kind
          : routeTypes[kind] ?? 'Неизвестный тип';
      return '$label · ${routeActions[action] ?? "Путь не определён"} · $count';
    }).toList();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<String>>(
    future: data,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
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
            if (loading)
              const LinearProgressIndicator()
            else if (snapshot.hasError)
              const Text('Проверьте подключение и версию службы.')
            else if (snapshot.requireData.isEmpty)
              const Text('Сейчас нет открытых соединений.')
            else
              for (final line in snapshot.requireData)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(line),
                ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: loading
                ? null
                : () {
                    final snapshot = _load();
                    setState(() {
                      data = snapshot;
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
