import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_settings.dart';

void main() {
  testWidgets('Android settings keep direct actions at 320 dp and double text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async => throw StateError('Unexpected $method'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: MobileSettings(client: client)),
      ),
    );
    expect(find.text('Приложения VPN'), findsOneWidget);
    expect(find.text('Профили маршрутизации'), findsOneWidget);
    for (final (label, detail) in [
      ('Сервер DNS', 'https://1.1.1.1/dns-query'),
      ('Режим темы', 'Тёмная'),
    ]) {
      final target = find.text(label);
      await tester.ensureVisible(target);
      final tile = find.ancestor(of: target, matching: find.byType(ListTile));
      expect(tester.getSize(tile).height, greaterThanOrEqualTo(48));
      await tester.tap(target);
      await tester.pumpAndSettle();
      final dialog = find.byWidgetPredicate((widget) => widget is Dialog);
      expect(dialog, findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.text(detail)),
        findsOneWidget,
      );
      Navigator.pop(tester.element(dialog));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });
}
