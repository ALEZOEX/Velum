import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/live_routes.dart';

void main() {
  testWidgets('a process group cannot confirm a mismatched profile', (
    tester,
  ) async {
    const active = Profile('socks5://b.invalid:443', 'private-active');
    final client = VelumClient(
      directory: Directory('unused'),
      daemonRequest: (_, _) async => {
        'entries': [
          {
            'kind': 'process',
            'action': 'proxy',
            'count': 2,
            'process': '/private/path',
          },
        ],
      },
    )
      ..state = 'running'
      ..status = {'activeProfile': active.fingerprint};
    client.profiles.addAll([
      const Profile('socks5://a.invalid:443', 'private'),
      active,
    ]);
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: LiveRoutes(client: client)));
    await tester.pumpAndSettle();
    expect(find.text('Процесс · Через прокси · 2'), findsOneWidget);
    expect(find.textContaining('правила выбранного профиля'), findsOneWidget);
    expect(find.textContaining('Симуляция'), findsNothing);
    expect(find.textContaining('private'), findsNothing);

    client
      ..selected = 1
      ..notifyListeners();
    await tester.pumpAndSettle();
    expect(find.textContaining('даёт прогноз'), findsOneWidget);
    expect(find.textContaining('правила выбранного профиля'), findsNothing);
    expect(find.text('Процесс · Через прокси · 2'), findsOneWidget);
  });

  testWidgets(
    'active routes are refreshed explicitly without showing endpoint metadata',
    (tester) async {
      var count = 0;
      final client = VelumClient(
        directory: Directory('unused'),
        daemonRequest: (path, body) async {
          expect(path, 'routes');
          expect(body, isNull);
          return {
            'entries': [
              if (++count == 1)
                {
                  'kind': 'geosite:epicgames',
                  'action': 'direct',
                  'count': 3,
                  'host': 'sensitive.test',
                },
            ],
          };
        },
      )..state = 'running';
      addTearDown(client.dispose);
      await tester.pumpWidget(MaterialApp(home: LiveRoutes(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('geosite:epicgames · Напрямую · 3'), findsOneWidget);
      expect(find.textContaining('sensitive'), findsNothing);
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      expect(find.text('Сейчас нет открытых соединений.'), findsOneWidget);
      expect(count, 2);
    },
  );
}
