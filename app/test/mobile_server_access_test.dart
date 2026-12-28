import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      ) {
    state = 'running';
    subscriptions.add(
      const Subscription(
        id: 'fixture',
        title: 'Северные серверы для мобильных устройств',
        url: 'https://example.invalid/list',
      ),
    );
    profiles.addAll(
      List.generate(
        188,
        (i) => parseProfile(
          'vless://synthetic-id@192.0.2.1:443?security=tls&type=xhttp'
          '&host=private.invalid&sni=front.${'same-region.' * 4}group${i ~/ 2}.node$i.invalid'
          '#${'Северная Европа ' * 3}Сервер $i',
          subscriptionId: 'fixture',
        ),
      ),
    );
  }

  final choices = <int>[];

  @override
  Future<void> activateProfile(int index) async {
    choices.add(index);
    selected = index;
    notifyListeners();
  }
}

void main() {
  late _Client client;

  setUp(() => client = _Client());
  tearDown(() => client.dispose());

  Future<void> tap(WidgetTester t, Finder target) async {
    expect(target.hitTestable(), findsOneWidget);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  Future<void> scrollTo(WidgetTester t, Finder target, Finder viewport) async {
    for (var i = 0; i < 15 && target.hitTestable().evaluate().isEmpty; i++) {
      await t.drag(viewport, const Offset(0, -180));
      await t.pumpAndSettle();
    }
    expect(target.hitTestable(), findsOneWidget);
  }

  Future<void> openPreview(WidgetTester t) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    final open = find.byKey(const ValueKey('quick-server'));
    await scrollTo(t, open, find.byKey(const ValueKey('home-feed')));
    await tap(t, open);
    await t.enterText(find.byType(TextField), 'XHTTP group93.');
    await t.pumpAndSettle();
    expect(find.text('Профилей 2 из 188'), findsOneWidget);
    final details = find.descendant(
      of: find.widgetWithText(ListTile, client.profiles.last.name),
      matching: find.byTooltip('Параметры сервера'),
    );
    final list = find.descendant(
      of: find.byKey(const ValueKey('quick-picker-content')),
      matching: find.byType(CustomScrollView),
    );
    await scrollTo(t, details, list);
    expect(t.getSize(details).shortestSide, greaterThanOrEqualTo(48));
    await tap(t, details);
    expect(client.choices, isEmpty);
  }

  testWidgets('Inspect long SNI before switching from the quick picker', (
    t,
  ) async {
    await openPreview(t);
    final sheet = find.byType(SingleChildScrollView).last;
    final sni = find.text(client.profiles.last.sni);
    await scrollTo(t, sni, sheet);
    expect(find.text('192.0.2.1:443'), findsOneWidget);
    expect(find.textContaining('synthetic-id'), findsNothing);
    expect(find.textContaining('private.invalid'), findsNothing);
    final choose = find.text('Выбрать сервер');
    await scrollTo(t, choose, sheet);
    await tap(t, choose);
    expect(client.choices, [187]);
    expect(find.text('Выбор сервера'), findsNothing);
    expect(find.text(client.profiles.last.name), findsOneWidget);
    expect(
      find.byKey(const ValueKey('arena-power')).hitTestable(),
      findsOneWidget,
    );
    expect(t.takeException(), isNull);
  });

  testWidgets('Refreshed profile cannot be switched to from an old preview', (
    t,
  ) async {
    await openPreview(t);
    client.profiles.last = client.profiles.last.copyWith(
      uri: 'trojan://synthetic@192.0.2.2:443',
    );
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('Выбрать сервер'), findsNothing);
    expect(find.text('Сервер изменился. Выберите его заново.'), findsOneWidget);
    final back = find.text('К списку');
    await scrollTo(t, back, find.byType(SingleChildScrollView).last);
    await tap(t, back);
    expect(find.text('Профилей 1 из 188'), findsOneWidget);
    expect(client.choices, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('Preview respects the VPN lock and follows reordered profiles', (
    t,
  ) async {
    await openPreview(t);
    final choose = find.text('Выбрать сервер');
    await scrollTo(t, choose, find.byType(SingleChildScrollView).last);
    client.state = 'reconnecting';
    client.notifyListeners();
    await t.pumpAndSettle();
    final button = find.widgetWithText(FilledButton, 'Выбрать сервер');
    expect(t.widget<FilledButton>(button).enabled, isFalse);
    await t.tapAt(t.getCenter(button));
    await t.pumpAndSettle();
    expect(client.choices, isEmpty);
    client.profiles.insert(1, client.profiles.removeLast());
    client.state = 'running';
    client.notifyListeners();
    await t.pumpAndSettle();
    await tap(t, choose);
    expect(client.choices, [1]);
    expect(find.text('Выбор сервера'), findsNothing);
    expect(t.takeException(), isNull);
  });
}
