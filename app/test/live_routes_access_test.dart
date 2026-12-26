import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/live_routes.dart';

void main() {
  testWidgets('a failed old client cannot interrupt the replacement request', (
    tester,
  ) async {
    final old = Completer<Map<String, dynamic>>();
    final current = Completer<Map<String, dynamic>>();
    for (final request in [old, current]) {
      final client = VelumClient(
        directory: Directory('unused'),
        daemonRequest: (_, _) => request.future,
      )..state = 'running';
      addTearDown(client.dispose);
      await tester.pumpWidget(MaterialApp(home: LiveRoutes(client: client)));
    }
    old.completeError(const FormatException('private.invalid'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Обновить'))
          .onPressed,
      isNull,
    );
    current.complete({
      'entries': [
        {'kind': 'final', 'action': 'proxy', 'count': 8},
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 8'), findsOneWidget);
  });

  testWidgets(
    'large text keeps route groups and refresh reachable on a phone',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.reset);
      const dataset = 'geosite:abcdefghijklmnopqrstuvwxyz012345';
      var calls = 0;
      final client = VelumClient(
        directory: Directory('unused'),
        daemonRequest: (_, _) async => {
          'entries': [
            if (++calls == 1) ...[
              {'kind': dataset, 'action': 'direct', 'count': 9},
              {'kind': 'private.invalid', 'action': 'unknown', 'count': 2},
            ],
          ],
        },
      )..state = 'running';
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery.withClampedTextScaling(
            minScaleFactor: 2,
            maxScaleFactor: 2,
            child: child!,
          ),
          home: LiveRoutes(client: client),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Всего соединений · 11'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      for (final label in [
        '$dataset · Напрямую · 9',
        'Тип правила неизвестен · Путь не определён · 2',
      ]) {
        await tester.ensureVisible(find.text(label));
        await tester.pumpAndSettle();
        expect(find.text(label).hitTestable(), findsOneWidget);
      }
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      expect(find.text('Сейчас нет открытых соединений.'), findsOneWidget);
    },
  );
}
