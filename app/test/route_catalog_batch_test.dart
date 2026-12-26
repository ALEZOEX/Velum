import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

class _Catalog {
  final first = Completer<Map<String, dynamic>>();
  final calls = <String?>[];
  final installed = {'geoip:local'};
  late final VelumClient client;

  _Catalog({bool android = true}) {
    Future<Map<String, dynamic>> request(
      String method,
      Map<String, dynamic>? body,
    ) async {
      expect(method, 'geodata');
      final id = body?['id'] as String?;
      calls.add(id);
      if (id == 'geoip:ru') return first.future;
      if (id != null) installed.add(id);
      return inventory();
    }

    final directory = Directory('unused');
    client = android
        ? VelumClient.android(directory: directory, request: request)
        : VelumClient(directory: directory, daemonRequest: request);
  }

  Map<String, dynamic> inventory({int size = 200}) => {
    'entries': [
      for (final id in [
        'geoip:ru',
        'geosite:ru',
        'geoip:local',
        'geoip:blocked',
        'geosite:other',
      ])
        {
          'id': id,
          'size': id == 'geosite:ru' ? size : 100,
          'count': 5,
          'sha256': 'a' * 64,
          'version': 'b' * 40,
          'installed': installed.contains(id),
          if (id == 'geoip:blocked') 'localError': 'cache',
          if (id == 'geosite:ru' && !installed.contains(id))
            'localError': 'integrity',
          if (id == 'geoip:local') ...{
            'updateAvailable': true,
            'installedVersion': 'c' * 40,
            'installedSha256': 'd' * 64,
          },
        },
    ],
  };

  void succeed({int size = 200}) {
    installed.add('geoip:ru');
    first.complete(inventory(size: size));
  }

  Future<void> open(WidgetTester tester) async {
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    client.settings.addAll({
      'routeMode': 'rules',
      'routeProfile': 'Current',
      'rules': [
        for (final id in [
          'geoip:ru',
          'geoip:ru',
          'geosite:ru',
          'geoip:local',
          'geoip:blocked',
          'geoip:absent',
        ])
          {
            'type': id.split(':').first,
            'value': id.split(':').last,
            'action': 'direct',
          },
      ],
      'routeProfiles': [
        {
          'name': 'Other',
          'routeMode': 'rules',
          'rules': [
            {'type': 'geosite', 'value': 'other', 'action': 'proxy'},
          ],
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: RouteCatalogPage(client: client),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('geoip:blocked, geoip:absent'), findsOneWidget);
    await tap(tester, 'Скачать для правил (2)');
    await tester.pumpAndSettle();
    expect(calls, [null]);
    expect(
      find.textContaining(
        'GeoIP · ru · 100 байт\nGeoSite · ru · 200 байт\nВсего — 300 байт.',
      ),
      findsOneWidget,
    );
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(target);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
  }
}

void main() {
  testWidgets('declining the exact list makes no installation requests', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.open(tester);
    await catalog.tap(tester, 'Отмена');
    await tester.pumpAndSettle();
    expect(catalog.calls, [null]);
  });

  testWidgets('a stale button cannot propose files from the previous rules', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.open(tester);
    await catalog.tap(tester, 'Отмена');
    await tester.pumpAndSettle();
    catalog.client.settings['rules'] = [];
    await catalog.tap(tester, 'Скачать для правил (2)');
    await tester.pumpAndSettle();
    expect(find.text('Скачать наборы'), findsNothing);
    expect(catalog.calls, [null]);
  });

  testWidgets(
    'serial installs report individual outcomes after Android recheck',
    (tester) async {
      final catalog = _Catalog();
      await catalog.open(tester);
      final settings = Map.of(catalog.client.settings);
      await catalog.tap(tester, 'Скачать наборы');
      expect(catalog.calls, [null, 'geoip:ru']);
      catalog.first.complete({'error': 'download'});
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
      expect(find.text('Скачать для правил (1)'), findsOneWidget);
      expect(catalog.client.settings, settings);
    },
  );

  testWidgets('desktop refreshes inventory after failure before continuing', (
    tester,
  ) async {
    final catalog = _Catalog(android: false);
    await catalog.open(tester);
    await catalog.tap(tester, 'Скачать наборы');
    catalog.first.completeError(const FormatException('sensitive details'));
    await tester.pumpAndSettle();
    expect(catalog.calls, [null, 'geoip:ru', null, 'geosite:ru']);
    expect(find.textContaining('sensitive details'), findsNothing);
    expect(find.text('GeoSite · ru — установлен и проверен.'), findsOneWidget);
  });

  for (final reason in [
    'cancel',
    'profile',
    'rules',
    'dispose',
    'size',
    'background',
  ]) {
    testWidgets('no second request after $reason', (tester) async {
      final catalog = _Catalog();
      await catalog.open(tester);
      await catalog.tap(tester, 'Скачать наборы');
      expect(catalog.calls, [null, 'geoip:ru']);
      switch (reason) {
        case 'cancel':
          await catalog.tap(tester, 'Остановить после текущего набора');
        case 'profile':
          catalog.client.settings['routeProfile'] = 'Changed';
        case 'rules':
          catalog.client.settings['rules'] = [];
        case 'dispose':
          await tester.pumpWidget(const SizedBox());
        case 'background':
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
      }
      catalog.succeed(size: reason == 'size' ? 201 : 200);
      await tester.pumpAndSettle();
      expect(catalog.calls, [null, 'geoip:ru']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('changing profile during confirmation invalidates the plan', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.open(tester);
    catalog.client.settings['routeProfile'] = 'Changed';
    await catalog.tap(tester, 'Скачать наборы');
    await tester.pumpAndSettle();
    expect(catalog.calls, [null]);
    expect(find.textContaining('Загрузка остановлена.'), findsOneWidget);
  });
}
