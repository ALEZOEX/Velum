import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_dataset.dart';
import 'package:velum/subscription_routing.dart';

import 'fixtures/subscription_http.dart';

const _uri = 'trojan://synthetic@shared.invalid:443#Node';
// First eight SHA-256 bytes of the subscription IDs "A" and "B".
const _markers = {'A': '559aead08264d579', 'B': 'df7e70e5021544f4'};
// Independent SHA-256 vectors for the compact JSON velum-rules-v1 lists
// with an empty geo revision and the three ordered rules below.
const _digests = {
  'A': '7e64fc3d5272637c80db8de1699a2900fde6e7d9e5d4305e2e4e2538d024530f',
  'B': 'ddc91998b8b259540353d91860cd824586d9a2d4f845ba0fdc03303e6c2ff054',
};
const _exclusion = 'global.invalid';

RouteProfile _policy(String id) => RouteProfile('Xray', 'rules', [
  {
    'type': 'domain',
    'action': 'direct',
    'value': '${id.toLowerCase()}.invalid',
  },
  {'type': 'protocol', 'action': 'proxy', 'value': 'tcp'},
  {'type': 'protocol', 'action': 'proxy', 'value': 'udp'},
]);

void main() {
  late File file;
  late VelumClient client;
  late String state;
  late String owner;
  late bool pending;
  Future<Map<String, dynamic>> Function()? nextStatus;
  final connects = <Map<String, dynamic>>[];

  Future<void> start({
    bool supported = true,
    bool approved = true,
    int selected = 0,
    String? digestOverride,
  }) async {
    final directory = await Directory.systemTemp.createTemp('velum-owner-');
    addTearDown(() => directory.delete(recursive: true));
    file = File('${directory.path}/profiles.json');
    await file.writeAsString(
      jsonEncode({
        'version': 2,
        'selected': selected,
        'exclusions': _exclusion,
        'profiles': [
          for (final id in _markers.keys)
            Profile(_uri, 'Node', id: 'node-$id', subscriptionId: id).toJson(),
        ],
        'subscriptions': [
          for (final id in _markers.keys)
            Subscription(
              id: id,
              title: id,
              url: 'https://feed.invalid/$id',
              fullXray: true,
              suggestedRouting: _policy(id),
              approvedRouting: approved ? _policy(id) : null,
            ).toJson(),
        ],
      }),
    );
    client = VelumClient(
      directory: directory,
      proxyManager: UnsupportedSystemProxyManager(
        configDirectory: directory,
        reason: 'Isolated test',
      ),
      daemonRequest: (method, body) async {
        switch (method) {
          case 'connect':
            connects.add(body!);
            state = 'running';
          case 'disconnect':
            pending = false;
            state = 'disconnected';
          case 'status':
            if (nextStatus case final read?) {
              nextStatus = null;
              return read();
            }
            break;
          default:
            throw StateError(method);
        }
        return {
          'state': state,
          'mode': 'proxy',
          if (supported) ...{
            'profileSourceSupported': true,
            'connectionPending': pending,
            'activeRuleDigest': state == 'running' && approved
                ? digestOverride ?? _digests[owner]
                : '',
          },
          if (state == 'running') ...{
            'activeProfile': const Profile(_uri, 'Node').fingerprint,
            if (supported) 'activeSource': _markers[owner],
          },
        };
      },
    );
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
    await client.initialize();
    expect(client.profiles, hasLength(2), reason: client.message);
  }

  setUp(() {
    connects.clear();
    state = 'running';
    owner = 'B';
    pending = false;
    nextStatus = null;
  });

  Map<String, dynamic> saved() => jsonDecode(file.readAsStringSync());

  test('queued deletion does not apply to a changed subscription', () async {
    state = 'disconnected';
    await start(approved: false);
    final oldProfiles = saved()['profiles'];
    // Both operations observe the same feed before the first write runs.
    final edit = client.configureSubscription('B', title: 'Edited source');
    final remove = client.removeSubscription('B');
    await Future.wait([edit, expectLater(remove, throwsFormatException)]);
    expect(saved()['profiles'], oldProfiles);
    expect(saved()['subscriptions'].last['title'], 'Edited source');
    expect(client.subscriptions.last.title, 'Edited source');
    // A new decision targets the updated feed and preserves source A,
    // even though its URI is identical to B's.
    await client.removeSubscription('B');
    expect(saved()['profiles'].single['subscriptionId'], 'A');
    expect(client.subscriptions.single.id, 'A');
  });

  void expectOwner(String id) {
    expect(client.running, isTrue);
    expect(client.activeProfileMismatch, isFalse);
    expect(client.usingSubscriptionRouting, isTrue);
    expect(client.profiles[client.selected].subscriptionId, id);
    for (final source in _markers.keys) {
      expect(client.isActiveSubscription(source), source == id);
    }
    final disk = saved();
    expect(disk['profiles'][disk['selected']]['subscriptionId'], id);
    expect(disk['settings']['routeMode'], 'global');
    expect(disk['settings']['rules'], isEmpty);
    expect(disk['exclusions'], _exclusion);
    for (final source in disk['subscriptions']) {
      expect(source['approvedRouting'], _policy(source['id']).toJson());
    }
  }

  void expectConnect(String id) {
    expect(connects, isNotEmpty, reason: client.message);
    final body = connects.last;
    expect(body['uri'], _uri);
    expect(body['profileSource'], _markers[id]);
    expect(body['settings']['routeMode'], 'rules');
    expect(body['settings']['rules'], _policy(id).rules);
    expect(body['exclusions'], isEmpty);
  }

  test('cold start restores B despite identical URI and saved A', () async {
    await start();
    await client.refresh();
    expectOwner('B');
    expect(connects, isEmpty);
    await expectLater(client.removeSubscription('B'), throwsFormatException);
    expect(saved()['subscriptions'], hasLength(2));
  });

  test(
    'digest matches the daemon vector, including rule order and revision',
    () {
      final rules = _policy('A').rules;
      final policy = RouteProfile('Xray', 'rules', [
        {...rules.first, 'value': 'edge.invalid'},
        ...rules.skip(1),
      ]);
      const expected =
          '6f9437b46e9bd3c74f3385f78e77344aa265c3a765639194a2888f1854dd7c59';
      expect(subscriptionRuleDigest(policy, GeoRevision.standard), expected);
      expect(
        subscriptionRuleDigest(policy, GeoRevision.updated),
        isNot(expected),
      );
      expect(
        subscriptionRuleDigest(
          policy.copyWith(rules: policy.rules.reversed.toList()),
          GeoRevision.standard,
        ),
        isNot(expected),
      );
    },
  );

  for (final operation in ['restore', 'replace']) {
    test(
      'pending retry after review blocks $operation without discarding policy',
      () async {
        state = 'disconnected';
        await start();
        final before = saved();
        final backup = client.exportBackup();
        final source = client.subscriptions.first;
        final review = await HttpOverrides.runZoned(
          () => client.previewSubscriptionReplacement(
            source,
            subscriptionTestUrl,
          ),
          createHttpClient: (_) => SubscriptionHttp(_uri),
        );
        pending = true;
        await expectLater(
          operation == 'restore'
              ? client.restoreBackup(backup)
              : review.apply(),
          throwsFormatException,
        );
        expect(client.status['connectionPending'], isTrue);
        expect(saved(), before);
        expect(client.subscriptions.first, same(source));
        expect(client.profiles, hasLength(2));
        expect(connects, isEmpty);
      },
    );
  }

  test(
    'stale idle response does not authorize deletion after a connect',
    () async {
      state = 'disconnected';
      await start();
      // Saving a selection normalizes the legacy fixture before the race.
      await client.select(0);
      final startCheck = Completer<void>();
      final checked = Completer<Map<String, dynamic>>();
      nextStatus = () {
        startCheck.complete();
        return checked.future;
      };
      final before = saved();
      final denied = expectLater(
        client.removeSubscription('A'),
        throwsFormatException,
      );
      await startCheck.future;
      owner = 'A';
      final connecting = client.reconnect();
      checked.complete({
        'state': 'disconnected',
        'profileSourceSupported': true,
        'activeRuleDigest': '',
        'connectionPending': false,
      });
      await Future.wait([connecting, denied]);
      expectConnect('A');
      expectOwner('A');
      expect(saved(), before);
    },
  );

  test(
    'cold B with A rules cannot claim its approved policy is active',
    () async {
      await start(selected: 1, digestOverride: _digests['A']);
      await client.refresh();
      expect(client.selected, 1);
      expect(client.isActiveSubscription('B'), isTrue);
      expect(client.activeProfileMismatch, isTrue);
      expect(client.usingSubscriptionRouting, isFalse);
      expect(connects, isEmpty);
      await expectLater(client.removeSubscription('B'), throwsFormatException);
      expect(
        saved()['subscriptions'].last['approvedRouting'],
        _policy('B').toJson(),
      );
    },
  );

  test(
    'same URI cannot acknowledge a different source in either direction',
    () async {
      await start();
      await client.activateProfile(0);
      expectConnect('A');
      expect(client.message, isNotEmpty);
      expectOwner('B');

      owner = 'A';
      await client.activateProfile(0);
      expectConnect('A');
      expectOwner('A');

      await client.activateProfile(1);
      expectConnect('B');
      expect(client.message, isNotEmpty);
      expectOwner('A');
      expect(connects, hasLength(3));
    },
  );

  for (final transient in ['error', 'disconnected']) {
    test('cold pending $transient cannot grant new consent', () async {
      state = transient;
      pending = true;
      await start(approved: false);
      final before = saved();
      await expectLater(
        client.setSubscriptionRouting(
          client.subscriptions.first,
          enabled: true,
        ),
        throwsFormatException,
      );
      expect(saved(), before);
      expect(client.subscriptions.first.approvedRouting, isNull);
      await client.disconnect();
      await client.setSubscriptionRouting(
        client.subscriptions.first,
        enabled: true,
      );
      expect(
        saved()['subscriptions'].first['approvedRouting'],
        _policy('A').toJson(),
      );
    });

    test(
      '$transient with pending connection keeps approval and source until disconnect',
      () async {
        await start();
        state = transient;
        pending = true;
        await client.refresh();
        expect(client.state, transient);
        final before = saved();
        await expectLater(
          client.setSubscriptionRouting(
            client.subscriptions.last,
            enabled: false,
          ),
          throwsFormatException,
        );
        await expectLater(
          client.removeSubscription('B'),
          throwsFormatException,
        );
        expect(saved(), before);
        expect(
          client.subscriptions.last.approvedRouting?.rules,
          _policy('B').rules,
        );

        await client.disconnect();
        expect(pending, isFalse);
        await client.setSubscriptionRouting(
          client.subscriptions.last,
          enabled: false,
        );
        expect(saved()['subscriptions'].last['approvedRouting'], isNull);
        await client.removeSubscription('B');
        expect(saved()['subscriptions'].single['id'], 'A');
        expect(saved()['profiles'].single['subscriptionId'], 'A');
      },
    );
  }

  test(
    'legacy daemon cannot silently replace approved rules with global settings',
    () async {
      state = 'disconnected';
      await start(supported: false);
      await client.reconnect();
      expect(connects, isEmpty);
      expect(client.message, isNotEmpty);
      expect(
        client.subscriptions.first.approvedRouting?.rules,
        _policy('A').rules,
      );
      expect(
        saved()['subscriptions'].first['approvedRouting'],
        _policy('A').toJson(),
      );
    },
  );

  test(
    'legacy daemon still connects without approved rules or new fields',
    () async {
      state = 'disconnected';
      await start(supported: false, approved: false);
      await client.reconnect();
      expect(client.running, isTrue);
      expect(connects.single, isNot(contains('profileSource')));
      expect(connects.single['settings']['routeMode'], 'global');
      expect(connects.single['exclusions'], [_exclusion]);
    },
  );
}
