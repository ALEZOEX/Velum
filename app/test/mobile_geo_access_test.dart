import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_routing.dart';

void main() {
  testWidgets('install first dataset and locate unavailable rules', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final installed = <String>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        expect(method, 'geodata');
        if (body != null) installed.add(body['id'] as String);
        return {
          'entries': [
            {
              'id': 'geoip:sample',
              'count': 1,
              'size': 100,
              'sha256': 'a' * 64,
              'version': 'b' * 40,
              'installed': installed.contains('geoip:sample'),
            },
          ],
        };
      },
    );
    addTearDown(client.dispose);
    client.settings['routeMode'] = 'rules';
    client.settings['rules'] = [
      {'type': 'geoip', 'value': 'sample', 'action': 'proxy'},
      {'type': 'geosite', 'value': 'missing', 'action': 'block'},
      {'type': 'geosite', 'value': 'missing', 'action': 'direct'},
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListView(
            children: [MobileRouting(client: client, compact: true)],
          ),
        ),
      ),
    );

    Future<void> tap(String label) async {
      final button = find.text(label);
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    expect(find.textContaining('Правило №1'), findsOneWidget);
    await tap('Проверить геобазы');
    await tap('Скачать для правил (1)');
    expect(installed, isEmpty);
    await tap('Скачать наборы');
    expect(installed, ['geoip:sample']);
    expect(client.routeCatalog['geoip'], contains('sample'));
    expect(find.text('Правила №2, №3 · geosite:missing'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.textContaining('Правило №2'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
