import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

class _Catalog {
  final calls = <String?>[];
  final first = Completer<void>();
  final installed = {'geoip:local'};
  String? conflict;
  String? failInstall;

  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic>? body,
  ) async {
    expect(method, 'geodata');
    final id = body?['id'] as String?;
    calls.add(id);
    if (id == 'geoip:ru') await first.future;
    if (id != null && id == failInstall) return {'error': 'download'};
    if (id != null) installed.add(id);
    return {
      'entries': [
        for (final name in [
          'geoip:ru',
          'geosite:ru',
          'geosite:steam',
          'geoip:local',
          'geoip:blocked',
          'geosite:invalid',
        ])
          {
            'id': name,
            'size': 100,
            'count': 5,
            'sha256': 'a' * 64,
            'version': 'b' * 40,
            if (name == 'geosite:ru' && conflict != null)
              conflict!: conflict == 'version' ? 'd' * 40 : 'e' * 64,
            'installed': installed.contains(name) || name == 'geosite:steam',
            if (name == 'geosite:ru' && !installed.contains(name))
              'localError': 'integrity',
            if (name == 'geosite:steam' && !installed.contains(name)) ...{
              'updateAvailable': true,
              'installedVersion': 'c' * 40,
              'installedSha256': 'd' * 64,
            },
            if (name == 'geoip:blocked') 'localError': 'cache',
            if (name == 'geosite:invalid') 'localError': 'invalid',
          },
      ],
    };
  }

  Future<void> open(WidgetTester tester) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: request,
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
        home: RouteCatalogPage(client: client),
      ),
    );
    await tester.pumpAndSettle();
    final action = find.widgetWithIcon(IconButton, Icons.checklist);
    expect(tester.getSize(action), const Size.square(48));
    await tester.tap(find.byTooltip('Выбрать наборы'));
    await tester.pumpAndSettle();
    expect(find.text('Все наборы · найдено 3 из 3'), findsOneWidget);
    await tap(tester, 'GeoIP · ru');
  }
}

Future<void> tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pump(const Duration(milliseconds: 350));
  await tester.tap(target);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  testWidgets('selection survives search, filtering and declining on 320dp', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.open(tester);
    await tester.drag(find.byType(ListView), const Offset(0, 400));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'steam');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Фильтр по состоянию'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.ancestor(
        of: find.text('Есть обновление'),
        matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Есть обновление · найдено 1 из 3'), findsOneWidget);
    await tap(tester, 'GeoSite · steam');
    await tap(tester, 'Скачать выбранные (2)');
    expect(
      find.textContaining(
        'GeoIP · ru · Скачать · 100 байт\n'
        'GeoSite · steam · Обновить · 100 байт\nВсего — 200 байт.',
      ),
      findsOneWidget,
    );
    await tap(tester, 'Отмена');
    await tester.pumpAndSettle();
    expect(catalog.calls, [null]);
    await tap(tester, 'Скачать выбранные (2)');
    await tap(tester, 'Скачать наборы');
    expect(catalog.calls, [null, 'geoip:ru']);
    catalog.first.complete();
    await tester.pumpAndSettle();
    expect(catalog.calls, [null, 'geoip:ru', 'geosite:steam']);
    expect(
      find.text('GeoSite · steam — установлен и проверен.'),
      findsOneWidget,
    );
  });

  testWidgets('empty search keeps hidden choices and allows cancellation', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.open(tester);
    await tester.drag(find.byType(ListView), const Offset(0, 400));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    expect(find.text('Все наборы · найдено 0 из 3'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    await tap(tester, 'Скачать выбранные (1)');
    expect(
      find.textContaining('GeoIP · ru · Скачать · 100 байт'),
      findsOneWidget,
    );
    await tap(tester, 'Отмена');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CheckboxListTile>(
            find.widgetWithText(CheckboxListTile, 'GeoIP · ru'),
          )
          .value,
      isTrue,
    );
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Отменить выбор'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Выбрать наборы'), findsOneWidget);
    expect(catalog.calls, [null]);
  });

  testWidgets(
    'after a partial failure only the failed download can be retried',
    (tester) async {
      final catalog = _Catalog()..failInstall = 'geoip:ru';
      await catalog.open(tester);
      await tap(tester, 'GeoSite · ru');
      await tap(tester, 'Скачать выбранные (2)');
      await tap(tester, 'Скачать наборы');
      catalog.first.complete();
      await tester.pumpAndSettle();
      expect(catalog.calls, [null, 'geoip:ru', null, 'geosite:ru']);
      expect(
        find.textContaining('GeoIP · ru — Не удалось скачать'),
        findsOneWidget,
      );
      expect(
        find.text('GeoSite · ru — установлен и проверен.'),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Выбрать наборы'));
      await tester.pumpAndSettle();
      expect(find.text('GeoSite · ru'), findsNothing);
      catalog.failInstall = null;
      await tap(tester, 'GeoIP · ru');
      await tap(tester, 'Скачать выбранные (1)');
      await tap(tester, 'Скачать наборы');
      await tester.pumpAndSettle();
      expect(catalog.calls, [null, 'geoip:ru', null, 'geosite:ru', 'geoip:ru']);
      expect(find.text('GeoIP · ru — установлен и проверен.'), findsOneWidget);
    },
  );

  testWidgets('exiting selection clears choices without downloading', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.open(tester);
    await tester.tap(find.byTooltip('Отменить выбор'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Выбрать наборы'));
    await tester.pumpAndSettle();
    expect(find.text('Скачать выбранные (0)'), findsOneWidget);
    expect(catalog.calls, [null]);
  });

  for (final reason in ['cancel', 'version', 'sha256', 'success']) {
    testWidgets('manual batch checks pending repair after $reason', (
      tester,
    ) async {
      final catalog = _Catalog();
      await catalog.open(tester);
      await tap(tester, 'GeoSite · ru');
      await tap(tester, 'Скачать выбранные (2)');
      expect(
        find.textContaining('GeoSite · ru · Скачать заново'),
        findsOneWidget,
      );
      await tap(tester, 'Скачать наборы');
      expect(catalog.calls, [null, 'geoip:ru']);
      if (reason == 'cancel') {
        await tap(tester, 'Остановить после текущего набора');
      } else if (reason != 'success') {
        catalog.conflict = reason;
      }
      catalog.first.complete();
      await tester.pumpAndSettle();
      expect(catalog.calls, [
        null,
        'geoip:ru',
        if (reason == 'success') 'geosite:ru',
      ]);
      if (catalog.conflict != null) {
        expect(
          find.textContaining('пропущен. Каталог изменился.'),
          findsOneWidget,
        );
      }
    });
  }
}
