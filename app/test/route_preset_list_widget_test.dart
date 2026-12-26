import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) async => throw StateError('Unexpected command'),
      );

  int writes = 0;

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    writes++;
    settings = {...settings, ...value};
    notifyListeners();
  }

  void start() {
    state = 'running';
    notifyListeners();
  }
}

void main() {
  late _Client client;
  const input = ValueKey('Список адресов');

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label).last;
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  Future<void> enter(WidgetTester t, String text) async {
    await t.enterText(find.byKey(input), text);
    await t.pumpAndSettle();
  }

  Future<void> open(WidgetTester t) async {
    client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 680);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await t.pumpAndSettle();
    await tap(t, 'Готовые режимы');
    await tap(t, 'Правила из списка');
  }

  testWidgets('block list validates every edit and saves only after review', (
    t,
  ) async {
    await open(t);
    final next = find.widgetWithText(FilledButton, 'Продолжить');
    expect(t.widget<FilledButton>(next).onPressed, isNull);
    await enter(t, 'one.example');
    expect(t.widget<FilledButton>(next).onPressed, isNotNull);
    await enter(t, 'one.example\n192.0.2.1/24');
    expect(find.textContaining('Строка 2.'), findsOneWidget);
    expect(t.widget<FilledButton>(next).onPressed, isNull);
    await enter(t, ' ONE.EXAMPLE\none.example\n192.0.2.0/24');
    expect(find.textContaining('Правил · 2 из 500'), findsOneWidget);
    expect(find.textContaining('Повторов пропущено · 1'), findsOneWidget);
    await tap(t, 'Блокировать');
    await tap(t, 'Продолжить');
    expect(find.textContaining('Блокировать · правил 2'), findsOneWidget);
    expect(client.writes, 0);
    final name = find.byKey(const ValueKey('Имя профиля'));
    await t.enterText(name, defaultRouteProfile);
    await tap(t, 'Сохранить');
    expect(find.text('Введите другое имя профиля.'), findsOneWidget);
    expect(client.writes, 0);
    await t.enterText(name, 'Список');
    await tap(t, 'Сохранить');
    expect(client.writes, 1);
    final profiles = RoutingProfiles.read(client.settings, android: true);
    expect(profiles.active.name, 'Список');
    expect(profiles.active.mode, 'rules');
    expect(profiles.active.rules, [
      {'type': 'domain', 'action': 'block', 'value': 'one.example'},
      {'type': 'cidr', 'action': 'block', 'value': '192.0.2.0/24'},
    ]);
    expect(profiles.others.single.name, defaultRouteProfile);
    expect(t.takeException(), isNull);
  });

  testWidgets('direct and all-address network warnings precede cancel', (
    t,
  ) async {
    await open(t);
    await tap(t, 'Напрямую');
    await enter(t, 'one.example\n::/0');
    expect(find.textContaining('раскрыть ваш IP'), findsOneWidget);
    await tap(t, 'Продолжить');
    expect(find.textContaining('раскрыть ваш IP'), findsOneWidget);
    expect(find.textContaining('префиксом /0'), findsOneWidget);
    expect(find.textContaining('DNS для этих доменов'), findsOneWidget);
    await tap(t, 'Отмена');
    expect(client.writes, 0);
    expect(client.settings['routeProfile'], defaultRouteProfile);
  });

  testWidgets('connecting during the proxy review prevents saving', (t) async {
    await open(t);
    await enter(t, 'one.example');
    await tap(t, 'Продолжить');
    expect(find.textContaining('Через прокси · правил 1'), findsOneWidget);
    client.start();
    await t.pumpAndSettle();
    await tap(t, 'Сохранить');
    expect(client.writes, 0);
    expect(client.running, isTrue);
    expect(client.settings['routeProfile'], defaultRouteProfile);
  });
}
