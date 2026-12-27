import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dataset.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/tray_service.dart';

const _policy = RouteProfile('Xray', 'rules', [
  {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);

void main() {
  late VelumClient client;
  late File store;
  late bool pending;
  late bool reportPending;
  late int stops;
  late List<Map<String, dynamic>> connects;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('velum-ownership-');
    addTearDown(() => directory.delete(recursive: true));
    store = File('${directory.path}/profiles.json');
    pending = false;
    reportPending = true;
    stops = 0;
    connects = [];
    client = VelumClient(
      directory: directory,
      proxyManager: UnsupportedSystemProxyManager(
        configDirectory: directory,
        reason: 'Isolated test',
      ),
      daemonRequest: (method, body) async {
        if (method == 'connect') connects.add(body!);
        if (method == 'disconnect') {
          stops++;
          pending = false;
        }
        if (method == 'status' ||
            method == 'connect' ||
            method == 'disconnect') {
          return {
            'state': 'disconnected',
            'profileSourceSupported': true,
            'activeSource': '',
            'activeRuleDigest': '',
            if (reportPending) 'connectionPending': pending,
          };
        }
        if (!method.startsWith('geodata')) throw StateError(method);
        final revision = method == 'geodata'
            ? GeoRevision.standard
            : GeoRevision.updated;
        return {
          'entries': [
            {
              'id': 'geoip:ru',
              'count': 1,
              'size': 1,
              'sha256': 'a' * 64,
              'version': revision.version,
              'installed': true,
              'installedVersion': revision.version,
              'installedSha256': 'a' * 64,
            },
          ],
        };
      },
    );
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
  });

  Future<void> start({bool autoConnect = false}) async {
    await store.writeAsString(
      jsonEncode({
        'version': 2,
        'selected': 0,
        'settings': {'autoConnect': autoConnect},
        'profiles': [
          for (final id in ['A', 'B'])
            Profile(
              'trojan://synthetic@shared.invalid:443#Node',
              'Node',
              id: 'node-$id',
              subscriptionId: id,
            ).toJson(),
        ],
        'subscriptions': [
          for (final id in ['A', 'B'])
            Subscription(
              id: id,
              title: id,
              url: 'https://feed.invalid/$id',
              approvedRouting: id == 'A' ? _policy : null,
            ).toJson(),
        ],
      }),
    );
    await client.initialize();
    expect(client.profiles, hasLength(2), reason: client.message);
  }

  test('cold auto-connect must not supersede a pending request', () async {
    // The service is resolving B. Its new URI and source are not active yet.
    pending = true;
    await start(autoConnect: true);
    expect(client.status['connectionPending'], isTrue);
    expect(connects, isEmpty);
    expect(client.profileSelectionLocked, isTrue);
    expect(client.protectionMayBeActive, isTrue);
    final tray = VelumTrayService(client: client);
    final button = tray.buildMenu().items!.firstWhere((i) => i.key == 'toggle');
    expect(button.label, 'Отменить подключение');
    expect(button.disabled, isFalse);
    await client.toggle();
    expect(stops, 1);
    expect(client.profileSelectionLocked, isFalse);
    expect(connects, isEmpty);
  });

  test('idle service still accepts auto-connect on startup', () async {
    await start(autoConnect: true);
    expect(connects, hasLength(1));
    expect(stops, 0);
  });

  test(
    'pending request invalidates an older diagnostic even after cancellation',
    () async {
      await start();
      final session = client.diagnosticSession;
      pending = true;
      await client.refresh();
      pending = false;
      await client.refresh();
      expect(client.diagnosticSession, isNot(session));
    },
  );

  test('a fresh pending status blocks a new Geo revision', () async {
    await start();
    await client.refreshRouteCatalog();
    await client.prepareGeoRevision(current: () => true, progress: (_) {});
    final before = await store.readAsString();
    // A request using the previous Geo data started after the last poll.
    pending = true;
    await expectLater(
      client.activateGeoRevision(client.preparedGeo!, current: () => true),
      throwsFormatException,
    );
    expect(client.geoRevision, GeoRevision.standard);
    expect(await store.readAsString(), before);
  });

  test('losing pending capability cannot authorize Geo activation', () async {
    await start();
    await client.refreshRouteCatalog();
    await client.prepareGeoRevision(current: () => true, progress: (_) {});
    final before = await store.readAsString();
    reportPending = false;
    await expectLater(
      client.activateGeoRevision(client.preparedGeo!, current: () => true),
      throwsFormatException,
    );
    expect(await store.readAsString(), before);
  });
}
