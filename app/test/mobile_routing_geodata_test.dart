import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_routing.dart';

void main() {
  for (final compact in [true, false]) {
    testWidgets(
      'check a required geo dataset from mobile routing (compact $compact)',
      (tester) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        var reads = 0;
        var installed = false;
        final client = VelumClient.android(
          directory: Directory('unused'),
          request: (method, body) async {
            expect(method, 'geodata');
            expect(body, isNull);
            reads++;
            return {
              'entries': [
                for (final type in ['geoip', 'geosite'])
                  {
                    'id': '$type:sample',
                    'count': 1,
                    'size': 100,
                    'sha256': 'a' * 64,
                    'version': 'b' * 40,
                    'installed': type == 'geoip' || installed,
                  },
              ],
            };
          },
        );
        addTearDown(client.dispose);
        client.settings['rules'] = [
          {'type': 'geoip', 'value': 'sample', 'action': 'proxy'},
          {'type': 'geosite', 'value': 'sample', 'action': 'block'},
        ];
        await tester.pumpWidget(
          MaterialApp(
            theme: arenaTheme(Brightness.dark),
            home: Scaffold(
              body: ListView(
                padding: const EdgeInsets.all(20),
                children: [MobileRouting(client: client, compact: compact)],
              ),
            ),
          ),
        );
        final check = find.text('Проверить геобазы');
        expect(check, findsNothing);
        client.settings['routeMode'] = 'rules';
        await client.refreshRouteCatalog();
        await tester.pumpAndSettle();
        expect(find.textContaining('Правило №2'), findsOneWidget);
        expect(find.textContaining('GeoSite'), findsOneWidget);
        expect(reads, 1);

        await tester.ensureVisible(check);
        await tester.pumpAndSettle();
        await tester.tap(check);
        await tester.pumpAndSettle();
        expect(find.text('Наборы GeoIP и GeoSite'), findsOneWidget);
        expect(reads, 2);

        installed = true;
        await tester.tap(find.byTooltip('Обновить список'));
        await tester.pumpAndSettle();
        expect(reads, 3);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(
          find.text(compact ? 'Маршрутизация' : 'Профили маршрутизации'),
          findsOneWidget,
        );
        expect(check, findsNothing);
        expect(find.textContaining('Правило №2'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
