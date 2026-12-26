import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_feeds.dart';
import 'package:velum/route_profiles.dart';

const _feed = RouteProfile('Feed', 'rules', [
  {'type': 'domain', 'value': 'example.org', 'action': 'proxy'},
]);
const _other = RouteProfile('Other', 'global', []);
const _direct = RouteProfile('Feed', 'rules', [
  {'type': 'domain', 'value': 'example.org', 'action': 'direct'},
]);

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused')) {
    state = 'disconnected';
    settings = {
      ...settings,
      'routeProfiles': [_feed.toJson(), _other.toJson()],
      'routeFeeds': {'Feed': 'https://feed.invalid/private'},
    };
  }

  final requests = <Completer<String>>[];

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<RouteProfile> downloadRouting(Uri url) async {
    final request = Completer<String>();
    requests.add(request);
    return importRouting(await request.future, android: false);
  }

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  test('unexpected 304 is rejected without claiming a redirect', () async {
    await expectLater(
      readRoutingResponse(HttpStatus.notModified, const Stream.empty()),
      throwsA(
        isA<FormatException>()
            .having((e) => e.message, 'status', contains('HTTP 304'))
            .having(
              (e) => e.message,
              'reason',
              isNot(contains('Перенаправления')),
            ),
      ),
    );
  });

  testWidgets(
    'ignore stale direct update and allow retry after malformed data',
    (tester) async {
      final client = _Client();
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );
      Future<void> refresh(String active) async {
        await tester.tap(find.text(active));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Обновить подписку Feed'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await refresh(defaultRouteProfile);
      final profiles = RoutingProfiles.read(client.settings, android: false);
      await client.saveSettings(profiles.select(profiles.others.last).patch());
      await tester.pump();
      final selected = client.settings;
      client.requests.single.complete(_direct.export());
      await tester.pumpAndSettle();
      expect(find.text('Обновить'), findsNothing);
      expect(client.settings, same(selected));

      await refresh('Other');
      client.requests[1].complete(
        _direct.export().replaceFirst('"direct"', 'null'),
      );
      await tester.pumpAndSettle();
      expect(find.text('Обновить'), findsNothing);
      expect(client.settings, same(selected));

      await refresh('Other');
      client.requests[2].complete(_direct.export());
      await tester.pumpAndSettle();
      expect(find.textContaining('Напрямую ·'), findsOneWidget);
      expect(client.settings, same(selected));
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      final after = RoutingProfiles.read(client.settings, android: false);
      expect(after.active.name, 'Other');
      expect(after.others.last.toJson(), _direct.toJson());
    },
  );
}
