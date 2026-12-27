import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_favorites.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      ) {
    state = 'disconnected';
    subscriptions.addAll(const [
      Subscription(id: 'a', title: 'Север', url: 'https://a.invalid/private'),
      Subscription(id: 'b', title: 'Север', url: 'https://b.invalid/private'),
    ]);
    profiles.addAll([
      for (var i = 1; i <= 188; i++)
        Profile(
          'trojan://fake@node$i.invalid:443?sni=front$i.invalid',
          'Осло',
          id: 'node-$i',
          subscriptionId: i == 1 ? 'a' : 'b',
          favorite: i == 188,
        ),
    ]);
  }

  final choices = <int>[];

  @override
  Future<void> activateProfile(int index) async {
    choices.add(index);
    selected = index;
    notifyListeners();
  }

  @override
  Future<void> updateSubscription(String id) async {
    expect(id, 'b');
    subscriptions[1] = subscriptions[1].copyWith(
      title: 'Запад',
      lastUpdated: DateTime.utc(2026, 12, 1),
    );
    profiles.removeLast();
    notifyListeners();
  }
}

void main() {
  late _Client client;
  setUp(() => client = _Client());
  tearDown(() => client.dispose());

  final tabs = find.byType(NavigationDestination);
  final field = find.byType(TextField);
  final list = find.byType(CustomScrollView);
  final actions = find.byTooltip('Действия с сервером');

  Future<void> tap(WidgetTester t, Finder target) async {
    if (target.evaluate().isEmpty) {
      await t.scrollUntilVisible(
        target,
        150,
        scrollable: find.byType(Scrollable).first,
      );
    }
    await Scrollable.ensureVisible(t.element(target), alignment: .5);
    await t.pumpAndSettle();
    await t.tap(target.hitTestable());
    await t.pumpAndSettle();
  }

  Future<void> mount(WidgetTester t) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    await tap(t, tabs.at(1));
  }

  testWidgets('open a duplicate source from a scrolled result and return', (
    t,
  ) async {
    await mount(t);
    await t.enterText(field, 'front');
    await t.pumpAndSettle();
    await t.drag(list, const Offset(0, -1600));
    await t.pumpAndSettle();
    final action = actions.hitTestable().first;
    final offset = t.widget<CustomScrollView>(list).controller!.offset;
    expect(offset, greaterThan(500));
    await t.tap(action);
    await t.pumpAndSettle();
    await tap(t, find.text('Открыть подписку'));
    expect(find.text('№2 Север'), findsOneWidget);
    expect(find.text('Серверы · 187'), findsOneWidget);
    expect(find.text('№1 Север'), findsNothing);
    expect(find.textContaining('private'), findsNothing);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field).controller!.text, 'front');
    expect(t.widget<CustomScrollView>(list).controller!.offset, offset);
    await tap(t, tabs.at(2));
    await t.enterText(field, '№2');
    await t.pumpAndSettle();
    expect(find.text('Серверов 187'), findsOneWidget);
    await t.drag(list, const Offset(0, -280));
    await t.pumpAndSettle();
    final cardsOffset = t.widget<CustomScrollView>(list).controller!.offset;
    expect(cardsOffset, greaterThan(0));
    await tap(t, tabs.at(1));
    expect(t.widget<CustomScrollView>(list).controller!.offset, offset);
    await tap(t, tabs.at(2));
    expect(t.widget<TextField>(field).controller!.text, '№2');
    expect(t.widget<CustomScrollView>(list).controller!.offset, cardsOffset);
    expect(client.choices, isEmpty);
  });

  testWidgets('a refresh and removal never redirect to a namesake', (t) async {
    await mount(t);
    await tap(t, find.byType(DropdownButton<String>));
    expect(find.text('187'), findsOneWidget);
    await tap(t, find.text('№2 Север').last);
    await t.enterText(field, 'Осло №188');
    await t.pumpAndSettle();
    expect(find.textContaining('Профилей 1 из 188'), findsOneWidget);
    await tap(t, actions);
    await tap(t, find.text('Открыть подписку'));
    await tap(t, find.text('Обновить'));
    expect(find.text('Запад'), findsOneWidget);
    expect(find.text('Серверы · 186'), findsOneWidget);
    await tap(t, find.byIcon(Icons.close));
    client.subscriptions.removeLast();
    client.profiles.removeWhere((p) => p.subscriptionId == 'b');
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('Подписка удалена'), findsOneWidget);
    expect(find.text('Север'), findsNothing);
    await tap(t, find.text('Назад к серверам'));
    expect(find.text('Все источники'), findsOneWidget);
    expect(find.text('Ничего не найдено'), findsOneWidget);
    expect(client.choices, isEmpty);
  });

  testWidgets('choosing through the source returns to VPN exactly once', (
    t,
  ) async {
    await mount(t);
    await t.enterText(field, '№188');
    await t.pumpAndSettle();
    await tap(t, actions);
    await tap(t, find.text('Открыть подписку'));
    await tap(t, find.text('Серверы · 187'));
    await t.enterText(field, 'front187.invalid');
    await t.pumpAndSettle();
    await tap(t, find.text('№187'));
    expect(client.choices, [186]);
    expect(
      t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
  });

  testWidgets('favorites use the same duplicate numbers and safe sources', (
    t,
  ) async {
    client.subscriptions[1] = client.subscriptions[1].copyWith(
      title: 'Bearer private-title',
    );
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    final result = showFavoriteServers(
      t.element(find.byType(Scaffold)),
      client,
    );
    await t.pumpAndSettle();
    expect(find.text('№1 · Север'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tap(t, find.text('№188 · Подписка'));
    expect(await result, same(client.profiles.last));
  });
}
