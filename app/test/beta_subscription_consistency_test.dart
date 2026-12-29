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
    expect(client.profiles[client.selected].subscriptionId, 'B');
    expect(client.profiles[client.selected].uri, _other);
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
    expect(attempts, hasLength(1));
    expect(attempts.single['uri'], _other);
    final body = attempts.single;
    expect(body['profileSource'], _b);
    expect(body['settings']['rules'], _policy('B').rules);
    expect(body['settings']['geoRevision'], GeoRevision.updated.version);
    expect(body['exclusions'], isEmpty);
  });

  group('Removing the selected source', () {
    late Directory directory;
    late VelumClient client;
    final attempts = <String>[];
    String source() => client.subscriptions.single.id;
    Profile current() => client.profiles[client.selected];
    VelumClient open() {
      final instance = VelumClient.android(
        directory: directory,
        request: (method, body) async {
          if (method == 'forgetSource') return {'forgotten': true};
          if (method == 'connect') attempts.add(body!['uri'] as String);
          return {'state': 'disconnected'};
        },
      )..state = 'disconnected';
      addTearDown(instance.dispose);
      return instance;
    }

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('velum-source-');
      addTearDown(() => directory.delete(recursive: true));
      attempts.clear();
      client = open();
      await client.importText('trojan://synthetic@local.invalid:443#First');
      await HttpOverrides.runZoned(
        () => client.importText(subscriptionTestUrl),
        createHttpClient: (_) => SubscriptionHttp('$_shared\n$_other'),
      );
      await client.select(1);
      await client.saveSettings({'autoConnect': true});
    });

    Future<void> checkColdStart() async {
      await client.shutdown();
      final cold = open();
      await cold.initialize();
      addTearDown(cold.shutdown);
      expect(cold.profiles, hasLength(1), reason: cold.message);
      expect(cold.profiles.single.subscriptionId, isNull);
      expect(cold.settings['autoConnect'], isFalse);
      expect(attempts, isEmpty);
    }

    for (final hide in [false, true]) {
      test('keep a sibling then stop auto-connect (hide=$hide)', () async {
        Future<void> remove() => hide
            ? client.hideSubscriptionProfile(current())
            : client.remove(client.selected);
        String warning() =>
            client.autoConnectRemovalNotice(source(), server: current());

        expect(warning(), isEmpty);
        await remove();
        expect(current().subscriptionId, source());
        expect(current().uri, _other);
        expect(client.settings['autoConnect'], isTrue);
        expect(warning(), contains('Автоподключение'));
        await remove();
        expect(current().subscriptionId, isNull);
        expect(client.settings['autoConnect'], isFalse);
        await checkColdStart();
      });
    }

    test('deleting the whole provider disarms auto-connect on disk', () async {
      expect(client.autoConnectRemovalNotice(source()), isNotEmpty);
      await client.removeSubscription(source());
      expect(client.subscriptions, isEmpty);
      await checkColdStart();
    });

    test('approval of an entirely hidden feed disarms auto-connect', () async {
      await client.hideSubscriptionProfile(current());
      final review = await HttpOverrides.runZoned(
        () => client.previewSubscription(client.subscriptions.single),
        createHttpClient: (_) => SubscriptionHttp(_shared),
      );
      expect(review.imported, 0);
      expect(review.removalNotice, contains('Автоподключение'));
      expect(client.settings['autoConnect'], isTrue);
      await review.apply();
      await checkColdStart();
    });

    test('unrelated deletion never disables auto-connect', () async {
      await client.select(0);
      expect(client.autoConnectRemovalNotice(source()), isEmpty);
      final id = current().id;
      await client.removeSubscription(source());
      expect(current().id, id);
      expect(client.settings['autoConnect'], isTrue);
    });

    test('standalone servers also keep their own group', () async {
      await client.importText('trojan://synthetic@other.invalid:443#Last');
      await client.select(0);
      await client.remove(0);
      expect(current().subscriptionId, isNull);
      expect(current().name, 'Last');
      expect(client.settings['autoConnect'], isTrue);
      await client.remove(client.selected);
      expect(current().subscriptionId, source());
      expect(client.settings['autoConnect'], isFalse);
    });

    test(
      'a failed write restores auto-connect and the selected server',
      () async {
        final file = File('${directory.path}/profiles.json');
        await file.rename('${file.path}.saved');
        await Directory(file.path).create();
        final id = source();
        await expectLater(
          client.removeSubscription(id),
          throwsA(isA<FileSystemException>()),
        );
        expect(client.settings['autoConnect'], isTrue);
        expect(source(), id);
        expect(current().uri, _shared);
        expect(current().subscriptionId, id);
      },
    );
  });
}
