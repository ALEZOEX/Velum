import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/live_routes.dart';

void main() {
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
