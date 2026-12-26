import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  late VelumClient client;

  setUp(() {
    client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
  });
  tearDown(() => client.dispose());

  Future<void> mount(WidgetTester t, {bool quickPick = true}) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: MobileServers(
            client: client,
            quickPick: quickPick,
            onSelected: () => fail('Unexpected selection'),
            onImport: () => fail('Unexpected import'),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  final filters = find.byTooltip('Протокол и транспорт');
  Finder choice(String label) => find.widgetWithText(ChoiceChip, label);

  testWidgets(
    'exact filters combine with search, favorites and source groups',
    (t) async {
      client.subscriptions.add(
        const Subscription(id: 'a', title: 'Focus', url: 'https://a.invalid'),
      );
      client.profiles.addAll([
        for (var i = 0; i < 184; i++)
          parseProfile('vless://test@node$i.invalid:443#North-XHTTP')
              .copyWith(favorite: true),
        parseProfile('trojan://test@example.invalid:443?type=xhttp#North')
            .copyWith(favorite: true),
        parseProfile('vless://test@example.invalid:443?type=xhttp#South')
            .copyWith(favorite: true),
        parseProfile('vless://test@b.invalid:443?type=xhttp#North-B'),
        parseProfile(
          'vless://test@a.invalid:443?type=splithttp#North-A',
          subscriptionId: 'a',
        ).copyWith(favorite: true),
      ]);
      final original = client.profiles.toList();
      await mount(t);
      await tap(t, find.byTooltip('Сортировка'));
      await tap(
        t,
        find.widgetWithText(CheckedPopupMenuItem<String>, 'По источнику'),
      );
      await tap(t, find.byTooltip('Только избранные'));
      await t.enterText(find.byType(TextField), 'North');
      await t.pumpAndSettle();
      await tap(t, filters);
      await tap(t, choice('XHTTP'));
      expect(find.text('Показать · 2'), findsOneWidget);
      await tap(t, choice('VLESS'));
      await tap(t, find.text('Показать · 1'));
      expect(find.text('Профилей 1 из 188'), findsOneWidget);
      expect(find.text('Focus · 1'), findsOneWidget);
      expect(find.text('North-A'), findsOneWidget);
      expect(find.byType(ListTile), findsOneWidget);
      await tap(t, filters);
      await tap(t, choice('TCP'));
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('North-A'), findsOneWidget);
      await tap(t, find.byTooltip('Сбросить протокол и транспорт'));
      expect(find.text('Профилей 186 из 188'), findsOneWidget);
      expect(client.selected, 0);
      expect(client.profiles, orderedEquals(original));
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'legacy VMess, UDP and unknown transport stay distinct from TCP',
    (t) async {
      final json = base64.encode(
        utf8.encode('{"net":"ws","add":"a.invalid","port":443}'),
      );
      client.profiles.addAll([
        Profile('vmess://$json', 'Legacy'),
        parseProfile('vless://test@b.invalid:443?type=raw#Raw'),
        parseProfile('hy2://test@c.invalid:443#UDP'),
        parseProfile('vless://test@d.invalid:443?type=private-value#TCP'),
      ]);
      await mount(t, quickPick: false);
      await tap(t, filters);
      expect(choice('UDP'), findsOneWidget);
      expect(choice('WS'), findsOneWidget);
      expect(find.textContaining('private-value'), findsNothing);
      await tap(t, choice('TCP'));
      await tap(t, find.text('Показать · 1'));
      expect(find.text('Raw'), findsOneWidget);
      await tap(t, find.byTooltip('Только избранные'));
      expect(find.text('Ничего не найдено'), findsOneWidget);
      await tap(t, find.text('Сбросить фильтры'));
      expect(find.textContaining('Профилей 4 '), findsOneWidget);
      expect(find.byType(InputChip), findsNothing);
      expect(client.selected, 0);
      expect(t.takeException(), isNull);
    },
  );
}
