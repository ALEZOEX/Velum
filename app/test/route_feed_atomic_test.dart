import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

const _active = RouteProfile('Active', 'rules', [
  {'type': 'geoip', 'value': 'test', 'action': 'proxy'},
]);
const _feed = RouteProfile('Feed', 'rules', [
  {'type': 'domain', 'value': 'example.org', 'action': 'proxy'},
]);
const _direct = RouteProfile('Feed', 'rules', [
  {'type': 'domain', 'value': 'example.org', 'action': 'direct'},
]);

class _Client extends VelumClient {
  _Client(Directory directory) : super(directory: directory);

  Completer<void>? catalog;

  @override
  RouteCatalog get routeCatalog => const {
    'geoip': {'test'},
  };

  @override
  Future<void> refreshRouteCatalog({String? install}) =>
      catalog?.future ?? Future.value();
}

void main() {
  late _Client client;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('velum-feed-race');
    client = _Client(directory);
    addTearDown(() async {
      client.dispose();
      await directory.delete(recursive: true);
    });
    await client.saveSettings({
      ...const RoutingProfiles(_active, [_feed]).patch(),
      'routeFeeds': {'Feed': 'https://feed.invalid/source'},
    });
  });

  Future<void> applyFeed() => client.saveSettings({
    ...const RoutingProfiles(_active, [_direct]).patch(),
    'routeFeeds': client.routeFeeds,
  });

  for (final change in ['selection', 'source', 'manual edit']) {
    test('feed validation cannot overwrite a newer $change', () async {
      final gate = client.catalog = Completer<void>();
      final pending = applyFeed();
      if (change == 'selection') {
        await client.saveSettings(
          const RoutingProfiles(_feed, [_active]).patch(),
        );
      } else if (change == 'manual edit') {
        await client.saveSettings({
          'rules': [
            {'type': 'domain', 'value': 'example.net', 'action': 'block'},
          ],
        });
      } else {
        await client.saveSettings({
          'routeFeeds': {'Feed': 'https://feed.invalid/replacement'},
        });
      }
      final before = client.exportBackup();
      final file = File('${client.directory.path}/profiles.json');
      final saved = await file.readAsString();
      gate.complete();
      await expectLater(pending, throwsFormatException);
      expect(client.exportBackup(), before);
      expect(await file.readAsString(), saved);
    });
  }

  test('appearance changes survive a successful feed update', () async {
    final gate = client.catalog = Completer<void>();
    final pending = applyFeed();
    await client.saveSettings({'theme': 'dark'});
    gate.complete();
    await pending;
    final after = RoutingProfiles.read(client.settings, android: false);
    expect(after.active.toJson(), _active.toJson());
    expect(after.others.single.toJson(), _direct.toJson());
    expect(client.settings['theme'], 'dark');
  });
}
