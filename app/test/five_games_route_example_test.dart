import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_rules.dart';

const _games = ['epicgames', 'steam', 'riot', 'xbox', 'playstation'];
final RouteCatalog _catalog = {
  'geosite': _games.toSet(),
  'geoip': {'ru'},
};

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) async => throw StateError('Unexpected command'),
      );

  @override
  RouteCatalog get routeCatalog => _catalog;

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  final bytes = File('../docs/examples/routing/five-games-proxy-ru-direct.json')
      .readAsBytesSync();
  final source = utf8.decode(bytes);
  final expected = [
    for (final game in _games)
      {'type': 'geosite', 'value': game, 'action': 'proxy'},
    {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
  ];

  for (final android in [false, true]) {
    test('five game domains precede GeoIP RU (android: $android)', () {
      final profile = importRouting(
        source,
        android: android,
        catalog: _catalog,
      );
      expect(profile.mode, 'rules');
      expect(profile.rules, expected);

      for (final rule in expected) {
        final type = rule['type']!;
        final missing = rule['value']!;
        final incomplete = {
          ..._catalog,
          type: _catalog[type]!.difference({missing}),
        };
        expect(
          () => importRouting(source, android: android, catalog: incomplete),
          throwsFormatException,
          reason: 'Missing $type:$missing',
        );
      }
    });
  }

  testWidgets('file preview counts all six rules and saves them in order', (
    tester,
  ) async {
    final client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    final before = {...client.settings};
    const picker = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(picker, (call) async {
      expect(call.method, 'pickGeo');
      return bytes;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Действия с профилем'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Импорт из файла'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Правил в профиле: 6.'), findsOneWidget);
    expect(client.settings, before);
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(client.settings, {
      ...before,
      'routeProfiles': [
        {
          'name': jsonDecode(source)['name'],
          'routeMode': 'rules',
          'rules': expected,
        },
      ],
    });
  });
}
