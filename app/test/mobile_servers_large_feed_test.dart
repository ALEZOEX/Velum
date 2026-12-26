import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      ) {
    state = 'disconnected';
    subscriptions.add(
      const Subscription(
        id: 'feed',
        title: 'Север',
        url: 'https://feed.invalid',
      ),
    );
    profiles.addAll([
      for (var i = 0; i < 188; i++)
        Profile(
          'vless://test@192.0.2.1:443?security=tls&sni=front.${'same-region.' * 4}node$i.invalid',
          i < 185 ? 'Восток $i' : 'Северная Европа ' * 4,
          id: 'server-$i',
          subscriptionId: 'feed',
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
}

void main() {
  testWidgets('Reopening the source restores the selected SNI and TCP order', (
    t,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    Widget screen({String? source}) => MaterialApp(
      theme: arenaTheme(Brightness.dark),
      home: Scaffold(
        body: MobileServers(
          client: client,
          initialSubscriptionId: source,
          onSelected: () {},
          onImport: () => fail('Unexpected import'),
        ),
      ),
    );

    await t.pumpWidget(screen(source: 'feed'));
    await t.tap(find.byTooltip('Сортировка'));
    await t.pumpAndSettle();
    await t.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'node187.invalid');
    await t.pumpAndSettle();
    await t.tap(find.text('№188'));
    await t.pumpAndSettle();
    expect(client.choices, [187]);

    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(screen(source: 'feed'));
    await t.pumpAndSettle();
    expect(find.text('node187.invalid'), findsOneWidget);
    expect(find.text('№188').hitTestable(), findsOneWidget);
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    await t.tap(find.byTooltip('Сортировка'));
    await t.pumpAndSettle();
    expect(
      t
          .widget<CheckedPopupMenuItem<String>>(
            find.widgetWithText(
              CheckedPopupMenuItem<String>,
              'По задержке TCP',
            ),
          )
          .checked,
      isTrue,
    );

    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(screen());
    await t.pumpAndSettle();
    expect(find.text('node187.invalid'), findsNothing);
    expect(client.choices, [187]);
  });

  testWidgets('Duplicate names keep their numbers across grouped searches', (
    t,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: MobileServers(
            client: client,
            onSelected: () {},
            onImport: () => fail('Unexpected import'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target.hitTestable());
      await t.pumpAndSettle();
    }

    Future<void> revealNumber(String number) async {
      await t.scrollUntilVisible(
        find.text(number),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();
    }

    await tap(find.byTooltip('Сортировка'));
    await tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По источнику'),
    );
    await t.enterText(find.byType(TextField), 'СЕВЕРНАЯ');
    await t.pumpAndSettle();
    expect(find.text('Север · 3'), findsOneWidget);
    await revealNumber('№186');
    expect(find.text('№186'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'node187.invalid');
    await t.pumpAndSettle();
    expect(find.text('Север · 1'), findsOneWidget);
    expect(find.text('№188'), findsOneWidget);
    await tap(find.byTooltip('Действия с сервером'));
    await tap(find.text('Параметры сервера'));
    expect(find.text(client.profiles.last.sni), findsOneWidget);
    expect(client.choices, isEmpty);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await tap(find.byTooltip('Очистить поиск'));
    expect(find.text('Север · 188'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'Северная');
    await t.pumpAndSettle();
    await revealNumber('№188');
    await tap(find.text('№188'));
    expect(client.choices, [187]);
    expect(t.takeException(), isNull);
  });
}
