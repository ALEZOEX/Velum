import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_lookup.dart';
import 'package:velum/route_profiles.dart';

const rules = [
  {'type': 'geosite', 'action': 'proxy', 'value': 'games'},
  {'type': 'domainExact', 'action': 'block', 'value': 'game.example'},
  {'type': 'domain', 'action': 'direct', 'value': 'game.example'},
  {'type': 'protocol', 'action': 'proxy', 'value': 'udp'},
  {'type': 'domainExact', 'action': 'block', 'value': 'cdn.game.example'},
  {'type': 'cidr', 'action': 'block', 'value': '192.0.2.128/25'},
  {'type': 'ip', 'action': 'proxy', 'value': '192.0.2.130'},
  {'type': 'cidr', 'action': 'direct', 'value': '2001:db8:0:0:8000::/65'},
  {'type': 'ip', 'action': 'block', 'value': '2001:db8::8000:0:0:1'},
];

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected command'),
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
}

void main() {
  final profiles = RoutingProfiles.read(
    {
      'routeMode': 'global',
      'rules': [
        ...rules,
        {'type': 'cidr', 'action': 'proxy', 'value': 'private.invalid'},
        {'type': 'domain', 'action': 'proxy', 'value': 'ru'},
      ],
    },
    android: true,
    retainLegacy: true,
  );

  test('matches only complete labels and keeps shadowed rows in order', () {
    expect(routeLookup(profiles, ' CDN.Game.Example ').toList(), [2, 4]);
    expect(routeLookup(profiles, 'game.example').toList(), [1, 2]);
    expect(routeLookup(profiles, 'v1.cdn.game.example'), {2});
    expect(routeLookup(profiles, 'notgame.example'), isEmpty);
    expect(routeLookup(profiles, 'game.example.invalid'), isEmpty);
    expect(routeLookup(profiles, 'private.invalid'), isEmpty);
    expect(routeLookup(profiles, 'RU'), {10});
  });

  test(
    'IP and network matches share address normalization with simulation',
    () {
      expect(routeLookup(profiles, '192.0.2.127'), isEmpty);
      expect(routeLookup(profiles, '192.0.2.128'), {5});
      expect(routeLookup(profiles, '192.0.2.130').toList(), [5, 6]);
      expect(routeLookup(profiles, '::ffff:192.0.2.130').toList(), [5, 6]);
      expect(routeLookup(profiles, '2001:db8::7fff:ffff:ffff:ffff'), isEmpty);
      expect(routeLookup(profiles, '2001:DB8:0:0:8000::1').toList(), [7, 8]);
    },
  );

  test('invalid input cannot fall back to substring matching', () {
    for (final query in [
      '',
      'game',
      '.game.example',
      'https://game.example',
      'game.example:443',
      '192.0.2.130/32',
      'fe80::1%lo',
      '192.0.2.300',
    ]) {
      expect(
        () => routeLookup(profiles, query),
        throwsFormatException,
        reason: query,
      );
    }
  });

  testWidgets('phone switches search modes and edits the original row', (
    tester,
  ) async {
    final client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    client.settings = {
      ...client.settings,
      'routeMode': 'rules',
      'rules': rules,
    };
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.75;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    Future<void> search(String value) async {
      final field = find.byType(TextField);
      await tester.ensureVisible(field);
      await tester.enterText(field, value);
      await tester.pumpAndSettle();
    }

    await search('cdn.game.example');
    expect(find.text('Найдено 1 из 9'), findsOneWidget);
    await tap(find.text('По адресу'));
    expect(find.text('Найдено 2 из 9'), findsOneWidget);
    expect(find.textContaining('Фактический маршрут'), findsOneWidget);
    await search('192.0.2.130/32');
    expect(find.textContaining('Введите один домен'), findsOneWidget);
    expect(find.textContaining('Найдено'), findsNothing);
    await search('192.0.2.130');
    expect(find.text('Найдено 2 из 9'), findsOneWidget);
    await tap(find.byTooltip('Фильтр по действию'));
    await tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'Через прокси'),
    );
    expect(find.text('Найдено 1 из 9 · Через прокси'), findsOneWidget);
    final edit = find.byTooltip('Изменить правило №7');
    await tester.scrollUntilVisible(
      edit,
      120,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byTooltip('Изменить правило №6'), findsNothing);
    expect(client.writes, 0);
    await tap(edit);
    final input = find.byKey(const ValueKey('IP-адрес'));
    await tester.ensureVisible(input);
    await tester.enterText(input, '192.0.2.131');
    await tester.pumpAndSettle();
    await tap(find.text('Сохранить'));
    expect(client.writes, 1);
    expect(client.settings['rules'], [
      ...rules.take(6),
      {...rules[6], 'value': '192.0.2.131'},
      ...rules.skip(7),
    ]);
    expect(find.text('Найдено 0 из 9 · Через прокси'), findsOneWidget);
    await tap(find.text('Сбросить фильтры'));
    // On reset the large-text help collapses and the header may scroll out.
    await tester.scrollUntilVisible(
      find.text('Правила · 9'),
      -160,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Правила · 9'), findsOneWidget);
    expect(
      tester.widget<FilterChip>(find.byType(FilterChip)).selected,
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });
}
