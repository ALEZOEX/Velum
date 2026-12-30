import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_settings.dart';
import 'package:velum/mobile.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_preset.dart';

void main() {
  testWidgets('Settings search keeps Android actions and clears on Back', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final calls = <String>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        calls.add(method);
        if (method == 'geodata' && body == null) return {'entries': []};
        throw StateError('Unexpected $method');
      },
    )..state = 'disconnected';
    addTearDown(client.dispose);
    var subscriptions = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MobileSettings(
            client: client,
            onSubscriptions: () => subscriptions = true,
          ),
        ),
      ),
    );
    final field = find.byType(TextField);
    Future<void> search(String input) async {
      await tester.enterText(field, input);
      await tester.pumpAndSettle();
    }

    await search('  ИГРЫ ');
    expect(find.textContaining('Готовые режимы'), findsOneWidget);
    expect(find.text('Приложения VPN'), findsNothing);
    await search('гео');
    expect(find.textContaining('Геобазы'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    final catalog = find.widgetWithText(ListTile, 'Геобазы');
    await tester.ensureVisible(catalog);
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(catalog);
    await tester.pumpAndSettle();
    expect(find.byType(RouteCatalogPage), findsOneWidget);
    expect(calls, ['geodata']);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'гео');
    calls.clear();
    final profiles = find.text('Профили маршрутизации');
    await tester.ensureVisible(profiles);
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(profiles);
    await tester.pumpAndSettle();
    expect(find.text('Готовые режимы'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'гео');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Приложения VPN'), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    await search('сеть');
    expect(find.text('Сервер DNS'), findsOneWidget);
    expect(find.text('MTU'), findsOneWidget);
    await search('Kill Switch');
    expect(find.text('Настройки VPN в Android'), findsOneWidget);
    expect(find.text('Сервер DNS'), findsNothing);
    await search('несуществующее');
    expect(find.textContaining('Ничего не найдено'), findsOneWidget);
    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(find.text('Сеть'), findsOneWidget);
    for (final query in [
      'управление подписками',
      'подписка',
      'ссылка подписки',
      'подписки',
    ]) {
      await search(query);
      expect(find.text('Управление подписками'), findsOneWidget, reason: query);
    }
    await tester.tap(find.text('Управление подписками'));
    await tester.pumpAndSettle();
    expect(subscriptions, isTrue);
    expect(calls, ['geodata']);
    expect(tester.takeException(), isNull);
  });

  for (final active in [false, true]) {
    testWidgets('Game domains lead to existing profiles (running: $active)', (
      tester,
    ) async {
      const vpn = MethodChannel('app.velum/vpn');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(vpn, (call) async {
        expect(call.method, 'protection');
        return {'supported': false};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(vpn, null));
      final requests = <String>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          requests.add(method);
          if (method == 'geodata' && body == null) return {'entries': []};
          throw StateError('Unexpected $method');
        },
      )..state = active ? 'running' : 'disconnected';
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: MobileSettings(client: client)),
        ),
      );
      for (final service in ['Steam', 'Epic', 'Riot', 'Xbox', 'PLAYSTATION']) {
        await tester.enterText(find.byType(TextField), service);
        await tester.pumpAndSettle();
        expect(
          find.text('Профили маршрутизации'),
          findsOneWidget,
          reason: service,
        );
        expect(find.text('Приложения VPN'), findsNothing);
        final mode = ['Steam', 'Epic'].contains(service)
            ? GeoRoutePreset.games
            : GeoRoutePreset.fiveGames;
        expect(find.textContaining(mode.summary), findsOneWidget);
        expect(
          find.textContaining('после отключения VPN'),
          active ? findsOneWidget : findsNothing,
        );
      }
      expect(requests, isEmpty);
      if (active) return;
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      for (final label in ['Профили маршрутизации', 'Готовые режимы']) {
        final target = find.text(label);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }
      final preset = find.text(GeoRoutePreset.fiveGames.title);
      await tester.scrollUntilVisible(
        preset,
        160,
        scrollable: find
            .descendant(
              of: find.byType(BottomSheet),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(preset, findsOneWidget);
      expect(requests, ['geodata']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Searching for subscription removal opens the actual tab', (
    t,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) => fail(method),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    await t.pumpWidget(MobileApp(client: client));
    final tabs = find.byType(NavigationDestination);
    await t.tap(tabs.last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'удалить подписку');
    await t.pumpAndSettle();
    await t.tap(find.text('Управление подписками'));
    await t.pumpAndSettle();
    int currentTab() =>
        t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;
    expect(currentTab(), 2);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(currentTab(), 0);
    expect(t.takeException(), isNull);
  });
}
