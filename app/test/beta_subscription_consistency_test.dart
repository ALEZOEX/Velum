import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dataset.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/subscription_routing.dart';

import 'fixtures/subscription_http.dart';

const _shared =
    'vless://00000000-0000-4000-8000-000000000001@shared.invalid:443#Node';
const _other =
    'vless://00000000-0000-4000-8000-000000000002@other.invalid:443#Other';
const _a = '559aead08264d579';
const _b = 'df7e70e5021544f4';

RouteProfile _policy(String id) => RouteProfile('Xray', 'rules', [
  {
    'type': 'domain',
    'action': id == 'B' ? 'block' : 'direct',
    'value': 'test.invalid',
  },
  {'type': 'protocol', 'action': 'proxy', 'value': 'tcp'},
  {'type': 'protocol', 'action': 'proxy', 'value': 'udp'},
]);

void main() {
  test('desktop auto-update cannot silently move next auto-connect from B block to A direct', () async {
    final path = await Directory.systemTemp.createTemp('velum-beta-source-');
    addTearDown(() => path.delete(recursive: true));
    final store = File('${path.path}/profiles.json');
    await store.writeAsString(
      jsonEncode({
        'version': 2,
        'selected': 1,
        'settings': {
          'autoConnect': true,
          'geoRevision': GeoRevision.updated.version,
        },
        'profiles': [
          for (final id in ['A', 'B'])
            Profile(
              _shared,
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
              url: id == 'B' ? subscriptionTestUrl : 'https://feed.invalid/a',
              approvedRouting: _policy(id),
              autoUpdate: id == 'B',
            ).toJson(),
        ],
      }),
    );
    var running = true;
    final attempts = <Map<String, dynamic>>[];
    VelumClient open() {
      final client = VelumClient(
        directory: path,
        proxyManager: UnsupportedSystemProxyManager(
          configDirectory: path,
          reason: 'Isolated test',
        ),
        daemonRequest: (method, body) async {
          if (method == 'connect') {
            attempts.add(body!);
            throw const FormatException('Synthetic rejection');
          }
          if (method != 'status') throw StateError(method);
          return {
            'state': running ? 'running' : 'disconnected',
            'mode': 'proxy',
            'profileSourceSupported': true,
            'connectionPending': false,
            'activeSource': running ? _b : '',
            'activeProfile': running
                ? const Profile(_shared, 'Node').fingerprint
                : '',
            'activeRuleDigest': running
                ? subscriptionRuleDigest(_policy('B'), GeoRevision.updated)
                : '',
          };
        },
      );
      addTearDown(client.dispose);
      return client;
    }

    final client = open();
    await client.initialize();
    expect(client.usingSubscriptionRouting, isTrue, reason: client.message);
    expect(client.isActiveSubscription('B'), isTrue);
    await HttpOverrides.runZoned(
      () => client.checkSubscriptionUpdates(),
      createHttpClient: (_) => SubscriptionHttp(_other),
    );
    expect(client.isActiveSubscription('B'), isTrue);
    expect(
      client.subscriptions.last.approvedRouting?.rules,
      _policy('B').rules,
    );
    expect(attempts, isEmpty);
    await client.shutdown();

    // A reboot leaves the daemon idle. No user has selected A.
    running = false;
    final next = open();
    await next.initialize();
    addTearDown(next.shutdown);
    expect(next.profiles, hasLength(2), reason: next.message);
    expect(
      attempts.map(
        (request) => (
          request['profileSource'],
          request['settings']['rules'].first['action'],
        ),
      ),
      isNot(contains((_a, 'direct'))),
      reason: 'A grants direct access to a domain blocked by B',
    );
    for (final body in attempts) {
      expect(body['profileSource'], _b);
      expect(body['settings']['rules'], _policy('B').rules);
      expect(body['settings']['geoRevision'], GeoRevision.updated.version);
      expect(body['exclusions'], isEmpty);
    }
  });
}
