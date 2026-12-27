import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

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
  });

  Map<String, dynamic> saved() => jsonDecode(file.readAsStringSync());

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
