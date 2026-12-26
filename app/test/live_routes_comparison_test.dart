import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/live_routes.dart';

void main() {
  testWidgets('manual refresh compares anonymous groups within one session', (
    tester,
  ) async {
    var requests = 0;
    var profile = 'initial';
    final client = VelumClient(
      directory: Directory('unused'),
      daemonRequest: (path, body) async {
        if (path == 'status') {
          return {'state': 'running', 'activeProfile': profile};
        }
        expect(path, 'routes');
        expect(body, isNull);
        return {
          'entries': [
            if (++requests == 1)
              {'kind': 'final', 'action': 'proxy', 'count': 2}
            else if (requests < 4)
              {
                'kind': 'geosite:epicgames',
                'action': 'direct',
                'count': 2,
                'host': 'secret.invalid',
              },
          ],
        };
      },
    );
    addTearDown(client.dispose);
    await client.refresh();
    await tester.pumpWidget(MaterialApp(home: LiveRoutes(client: client)));
    await tester.pumpAndSettle();
    expect(find.textContaining('Откройте нужное приложение'), findsOneWidget);
    expect(requests, 1);

    Future<void> refresh() async {
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
    }

    await refresh();
    expect(find.text('geosite:epicgames · Напрямую · +2'), findsOneWidget);
    expect(find.text('По умолчанию · Через прокси · −2'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    await refresh();
    expect(
      find.text('Число соединений в каждой группе прежнее.'),
      findsOneWidget,
    );
    await refresh();
    expect(find.text('Сейчас нет открытых соединений.'), findsOneWidget);
    expect(find.text('geosite:epicgames · Напрямую · −2'), findsOneWidget);
    profile = 'other';
    await client.refresh();
    await tester.pumpAndSettle();
    await refresh();
    expect(find.textContaining('в каждой группе'), findsNothing);
    expect(find.textContaining('epicgames'), findsNothing);
    expect(requests, 5);
  });
}
