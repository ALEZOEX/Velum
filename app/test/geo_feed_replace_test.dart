import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

const _old = RouteProfile('Feed', 'rules', [
  {'type': 'domain', 'value': 'example.org', 'action': 'proxy'},
]);

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused')) {
    state = 'disconnected';
    settings = {
      ...settings,
      'routeProfiles': [_old.toJson()],
      'routeFeeds': {'Feed': 'https://feed.invalid/private'},
    };
  }

  final response = Completer<String>();
  @override
  RouteCatalog routeCatalog = {};

  @override
  Future<RouteProfile> downloadRouting(Uri url) async => importRouting(
    await response.future,
    android: false,
    catalog: routeCatalog,
  );

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  Future<_Client> start(WidgetTester tester) async {
    final client = _Client();
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.tap(find.text(defaultRouteProfile));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Обновить подписку Feed'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    return client;
  }

  for (final type in ['geoip', 'geosite']) {
    final update = RouteProfile('Feed', 'rules', [
      {'type': type, 'value': 'sample', 'action': 'direct'},
    ]).export();

    testWidgets('reject $type lost during review', (tester) async {
      final client = await start(tester);
      final before = client.exportBackup();
      client.routeCatalog = {
        type: {'sample'},
      };
      client.response.complete(update);
      await tester.pumpAndSettle();
      client.routeCatalog = {};
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      expect(client.exportBackup(), before);
      expect(find.textContaining('«sample»'), findsOneWidget);
      expect(find.textContaining('совместимый профиль'), findsOneWidget);
    });

    testWidgets('unknown $type never reaches review', (tester) async {
      final client = await start(tester);
      final before = client.exportBackup();
      client.response.complete(update);
      await tester.pumpAndSettle();
      expect(client.exportBackup(), before);
      expect(find.text('Обновить'), findsNothing);
      expect(find.textContaining('«sample»'), findsOneWidget);
      expect(find.textContaining('совместимый профиль'), findsOneWidget);
    });
  }

  testWidgets('installed dataset permits an approved replacement', (
    tester,
  ) async {
    final client = await start(tester);
    final feeds = client.routeFeeds;
    const updated = RouteProfile('Feed', 'rules', [
      {'type': 'geoip', 'value': 'sample', 'action': 'block'},
    ]);
    client.routeCatalog = {
      'geoip': {'sample'},
    };
    client.response.complete(updated.export());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    final profiles = RoutingProfiles.read(client.settings, android: false);
    expect(profiles.active.name, defaultRouteProfile);
    expect(profiles.others.single.toJson(), updated.toJson());
    expect(client.routeFeeds, feeds);
  });

  testWidgets('explain a concurrent edit during download', (tester) async {
    final client = await start(tester);
    await client.saveSettings({
      'routeFeeds': {'Feed': 'https://feed.invalid/edited'},
    });
    final before = client.exportBackup();
    await tester.pump();
    client.response.complete(_old.copyWith(mode: 'global').export());
    await tester.pumpAndSettle();
    expect(client.exportBackup(), before);
    expect(find.text('Обновить'), findsNothing);
    expect(find.textContaining('Настройки изменились'), findsOneWidget);
  });

  testWidgets('failed request keeps the feed and hides its URL', (
    tester,
  ) async {
    final client = await start(tester);
    final before = client.exportBackup();
    client.response.completeError(HttpException(client.routeFeeds['Feed']!));
    await tester.pumpAndSettle();
    expect(client.exportBackup(), before);
    expect(find.textContaining('private'), findsNothing);
    expect(find.textContaining('Повторите'), findsOneWidget);
  });
}
