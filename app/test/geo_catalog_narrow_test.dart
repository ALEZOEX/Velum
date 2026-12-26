import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

void main() {
  testWidgets(
    'Geo filters stay usable over the keyboard and preserve selection',
    (tester) async {
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, body) async {
          expect(body, isNull);
          return {
            'entries': [
              for (final id in [
                'geoip:ru',
                'geosite:epicgames',
                'geosite:steam',
              ])
                {
                  'id': id,
                  'size': 100,
                  'count': 5,
                  'sha256': 'a' * 64,
                  'version': 'b' * 40,
                  'installed': false,
                  if (id == 'geosite:steam') 'localError': 'integrity',
                },
            ],
          };
        },
      );
      addTearDown(client.dispose);
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(
          theme: arenaTheme(Brightness.dark),
          home: RouteCatalogPage(client: client, importIds: const {'geoip:ru'}),
        ),
      );
      await tester.pumpAndSettle();
      final pending = find.text('Выбрать для импорта (1)');
      await tester.ensureVisible(pending);
      await tester.pumpAndSettle();
      await tester.tap(pending);
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      await tester.enterText(field, 'epicgames');
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      await tester.pumpAndSettle();
      expect(find.text('GeoSite · epicgames'), findsOneWidget);
      expect(
        find.text('Все наборы · найдено 1 из 3').hitTestable(),
        findsOneWidget,
      );

      Future<void> filter(String label) async {
        await tester.tap(find.byTooltip('Фильтр по состоянию'));
        await tester.pumpAndSettle();
        final option = find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
        );
        await tester.ensureVisible(option);
        await tester.pumpAndSettle();
        expect(tester.getBottomLeft(option).dy, lessThanOrEqualTo(308));
        await tester.tap(option);
        await tester.pumpAndSettle();
      }

      await filter('Не скачаны');
      expect(
        find.text('Не скачаны · найдено 1 из 3').hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Очистить поиск'));
      await tester.pumpAndSettle();
      expect(find.text('Не скачаны · найдено 2 из 3'), findsOneWidget);
      await filter('Все наборы');
      await tester.enterText(field, ' GeoIP:RU ');
      await tester.pumpAndSettle();
      expect(find.text('Все наборы · найдено 1 из 3'), findsOneWidget);
      expect(
        tester
            .widget<CheckboxListTile>(find.byKey(const ValueKey('geoip:ru')))
            .value,
        isTrue,
      );
      expect(find.text('Скачать выбранные (1)'), findsOneWidget);
    },
  );
}
