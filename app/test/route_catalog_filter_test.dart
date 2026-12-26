import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

Map<String, dynamic> inventory({bool repaired = false}) {
  final base = {
    'size': 100,
    'count': 5,
    'sha256': 'a' * 64,
    'version': 'b' * 40,
    'installed': false,
  };
  return {
    'entries': [
      {...base, 'id': 'geoip:ru'},
      {
        ...base,
        'id': 'geosite:category-ru',
        'installed': true,
        'updateAvailable': true,
        'installedVersion': 'c' * 40,
        'installedSha256': 'd' * 64,
      },
      {...base, 'id': 'geosite:epicgames', 'localError': 'cache'},
      {
        ...base,
        'id': 'geosite:steam',
        'installed': repaired,
        if (!repaired) 'localError': 'integrity',
      },
    ],
  };
}

Future<void> open(WidgetTester tester, VelumClient client) async {
  addTearDown(client.dispose);
  tester.view.physicalSize = const Size(320, 568);
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = 1.5;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    MaterialApp(
      theme: arenaTheme(Brightness.dark),
      home: RouteCatalogPage(client: client),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> select(WidgetTester tester, String label) async {
  await tap(tester, find.byTooltip('Фильтр по состоянию'));
  await tap(
    tester,
    find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
    ),
  );
}

void main() {
  testWidgets('a damaged file can be retried above the phone navigation bar', (
    tester,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) async => {
        'entries': [(inventory()['entries'] as List).last],
      },
    );
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 48, bottom: 48);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: RouteCatalogPage(client: client),
      ),
    );
    await tester.pumpAndSettle();
    final retry = find.text('Скачать заново');
    final action = find.ancestor(of: retry, matching: find.byType(OutlinedButton));
    expect(tester.getBottomLeft(action).dy, lessThanOrEqualTo(592));
    expect(tester.getSize(action).height, greaterThanOrEqualTo(48));
    expect(retry.hitTestable(), findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(find.text('Скачать GeoSite · steam?'), findsOneWidget);
  });

  testWidgets('search and status filter keep the verified catalog intact', (
    tester,
  ) async {
    final requests = <Object?>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, body) async {
        requests.add(body);
        return inventory();
      },
    );
    await open(tester, client);
    await tester.enterText(find.byType(TextField), ' RU ');
    await tester.pumpAndSettle();
    expect(find.text('Все наборы · найдено 2 из 4'), findsOneWidget);
    await select(tester, 'Не скачаны');
    expect(find.text('GeoIP · ru'), findsOneWidget);
    await tap(tester, find.byTooltip('Обновить список'));
    expect(find.text('Не скачаны · найдено 1 из 4'), findsOneWidget);
    await select(tester, 'Есть обновление');
    await tap(tester, find.text('Обновить'));
    expect(find.text('Скачать GeoSite · category-ru?'), findsOneWidget);
    await tap(tester, find.text('Отмена'));
    await select(tester, 'С ошибками');
    expect(find.text('С ошибками · найдено 0 из 4'), findsOneWidget);
    await tap(tester, find.byTooltip('Очистить поиск'));
    expect(find.text('С ошибками · найдено 2 из 4'), findsOneWidget);
    expect(client.routeCatalog['geosite'], {'category-ru'});
    expect(requests, [null, null]);
  });

  testWidgets(
    'repair posts once and reports success after leaving the filtered list',
    (tester) async {
      final pending = Completer<Map<String, dynamic>>();
      final posts = <Object?>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, body) async {
          if (body == null) return inventory();
          posts.add(body);
          return pending.future;
        },
      );
      await open(tester, client);
      await select(tester, 'С ошибками');
      await tester.enterText(find.byType(TextField), 'GeoSite:STEAM');
      await tester.pumpAndSettle();
      await tap(tester, find.text('Скачать заново'));
      expect(posts, isEmpty);
      await tester.ensureVisible(find.text('Скачать'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Скачать'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.refresh))
            .onPressed,
        isNull,
      );
      pending.complete(inventory(repaired: true));
      await tester.pumpAndSettle();
      expect(
        find.text('GeoSite · steam — Набор установлен и проверен.'),
        findsOneWidget,
      );
      expect(find.text('С ошибками · найдено 0 из 4'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await select(tester, 'Установлены');
      expect(find.text('Установлены · найдено 1 из 4'), findsOneWidget);
      expect(find.text('Установлен и проверен'), findsOneWidget);
      expect(posts, [
        {'id': 'geosite:steam'},
      ]);
    },
  );

  testWidgets(
    'a failed filtered download keeps the missing entry available for retry',
    (tester) async {
      final requests = <Object?>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, body) async {
          requests.add(body);
          return body == null ? inventory() : {'error': 'download'};
        },
      );
      await open(tester, client);
      await select(tester, 'Не скачаны');
      await tap(tester, find.text('Скачать'));
      await tap(tester, find.text('Скачать').last);
      expect(
        find.textContaining('GeoIP · ru — Не удалось скачать'),
        findsOneWidget,
      );
      expect(find.text('Не скачаны · найдено 1 из 4'), findsOneWidget);
      expect(find.text('Скачать'), findsOneWidget);
      expect(requests, [
        null,
        {'id': 'geoip:ru'},
        null,
      ]);
    },
  );
}
