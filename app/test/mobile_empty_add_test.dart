import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

void main() {
  testWidgets(
    'Double tap on Добавить in empty Подписки opens one import dialog',
    (tester) async {
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async => throw StateError('Unexpected $method'),
      )..state = 'disconnected';
      addTearDown(client.dispose);
      await tester.pumpWidget(MobileApp(client: client));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(NavigationDestination).at(2));
      await tester.pumpAndSettle();

      final add = find.byKey(const ValueKey('empty-add'));
      await tester.ensureVisible(add);
      await tester.pumpAndSettle();
      // The first tap may install a modal barrier before the next pointer down.
      final point = tester.getCenter(add);
      await tester.tap(add);
      await tester.tapAt(point);
      await tester.pumpAndSettle();

      final input = find.byKey(
        const ValueKey('arena-import-input'),
        skipOffstage: false,
      );
      expect(input, findsOneWidget);
      final close = find.bySemanticsLabel('Закрыть импорт');
      expect(close, findsOneWidget);
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(input, findsNothing);
      expect(add.hitTestable(), findsOneWidget);
    },
  );
}
