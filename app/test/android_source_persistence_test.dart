import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

import 'fixtures/subscription_http.dart';

const _approved = RouteProfile('Xray', 'rules', [
  {'type': 'domain', 'value': 'direct.invalid', 'action': 'direct'},
  {'type': 'domain', 'value': 'blocked.invalid', 'action': 'block'},
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);
const _source = Subscription(
  id: 'feed',
  url: subscriptionTestUrl,
  title: 'Feed',
  approvedRouting: _approved,
  suggestedRouting: _approved,
  originalOnly: true,
  autoUpdate: true,
);
const _old = Profile(
  'trojan://synthetic@old.invalid:443',
  'Old',
  id: 'old',
  subscriptionId: 'feed',
);
const _next = 'trojan://synthetic@new.invalid:443#New';
final _identity = '10203:${base64Encode(List.filled(32, 9))}';
final _apps = {'org.example.private': _identity};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File store;
  late VelumClient client;
  final connections = <Map<String, dynamic>>[];
  Completer<void>? started;
  Completer<void>? release;
  final forgotten = <String>[];
  Completer<bool>? cleanup;

  VelumClient open() {
    final result = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        if (method == 'forgetSource') {
          expect(body!.keys, ['source']);
          forgotten.add(body['source'] as String);
          return {'forgotten': await cleanup?.future ?? true};
        }
        if (method == 'validateAppScope') return {'valid': true};
        if (method == 'connect') {
          connections.add(body!);
          started?.complete();
          await release?.future;
        }
        return {'state': 'disconnected', 'mode': 'tun'};
      },
    )..state = 'disconnected';
    addTearDown(() async {
      await result.shutdown();
      result.dispose();
    });
    return result;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-source-');
    addTearDown(() => directory.delete(recursive: true));
    store = File('${directory.path}/profiles.json');
    started = release = null;
    cleanup = null;
    forgotten.clear();
    connections.clear();
    client = open()
      ..subscriptions.add(_source)
      ..profiles.add(_old);
  });

  test(
    'failed native invalidation preserves the approved policy on disk',
    () async {
      await client.setAndroidSourceApps(_source, 'except', _apps);
      final approved = client.subscriptions.single;
      final before = await store.readAsBytes();
      cleanup = Completer<bool>();
      final revoking = client.setSubscriptionRouting(approved, enabled: false);
      await pumpEventQueue();
      expect(forgotten, hasLength(2));
      expect(forgotten.first, matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(forgotten.last, forgotten.first);
      final error = expectLater(revoking, throwsFormatException);
      cleanup!.complete(false);
      await error;
      expect(client.subscriptions.single, same(approved));
      expect(await store.readAsBytes(), orderedEquals(before));
      expect(client.profileSelectionLocked, isFalse);
    },
  );

  test('no stale reconnect during a blocked recovery write', () async {
    final backup = client.exportBackup();
    cleanup = Completer<bool>();
    final restore = client.restoreBackup(backup);
    await pumpEventQueue();
    expect(forgotten, ['all']);
    expect(client.profileSelectionLocked, isTrue);
    await client.reconnect();
    expect(connections, isEmpty);
    cleanup!.complete(true);
    await restore;
    expect(client.profileSelectionLocked, isFalse);
    expect(client.subscriptions.single.approvedRouting, isNull);
    await client.reconnect();
    expect(connections, hasLength(1));
    expect(connections.single.containsKey('androidAppScope'), isFalse);
  });

  test('automatic refresh and cold start retain the approved scope even when a local URI matches', () async {
    client.profiles.add(const Profile(_next, 'Local', id: 'local'));
    await client.setAndroidSourceApps(_source, 'only', _apps);
    await client.saveExclusions('outside.invalid');
    await client.saveSettings({'autoConnect': true});
    await HttpOverrides.runZoned(
      () => client.checkSubscriptionUpdates(),
      createHttpClient: (_) => SubscriptionHttp(_next),
    );
    expect(client.subscriptions.single.lastUpdated, isNotNull);
    expect(client.subscriptions.single.suggestedRouting, isNull);
    await client.shutdown();

    final restored = open();
    await restored.initialize();
    expect(restored.profiles[restored.selected].subscriptionId, _source.id);
    final request = connections.single;
    expect(request['uri'], _next);
    expect(request['profileSource'], matches(r'^[0-9a-f]{16}$'));
    expect(request['androidAppScope'], {'mode': 'only', 'identities': _apps});
    expect(request['exclusions'], isEmpty);
    expect(request['settings']['rules'], _approved.rules.skip(1).toList());
    expect(
      restored.subscriptions.single.approvedRouting!.rules,
      _approved.rules,
    );
    expect(restored.exportBackup(), isNot(contains(_identity)));
  });

  for (final restore in [false, true]) {
    final operation = restore ? 'restore' : 'deletion';
    test(
      '$operation cannot discard a scope while Android is accepting the connection',
      () async {
        await client.setAndroidSourceApps(_source, 'except', _apps);
        final before = await store.readAsString();
        final backup = client.exportBackup();
        started = Completer<void>();
        release = Completer<void>();
        final pending = client.reconnect();
        try {
          await Future.any([started!.future, pending]);
          expect(started!.isCompleted, isTrue);
          expect(client.busy, isTrue);
          await expectLater(
            restore
                ? client.restoreBackup(backup)
                : client.removeSubscription(_source.id),
            throwsFormatException,
          );
          expect(client.subscriptions.single.androidApps.identities, _apps);
          expect(await store.readAsString(), before);
        } finally {
          release!.complete();
          await pending;
        }
      },
    );
  }

  test(
    'revocation followed by approval cannot revive a previous direct exception',
    () async {
      await client.setAndroidSourceApps(_source, 'except', _apps);
      await client.setSubscriptionRouting(
        client.subscriptions.single,
        enabled: false,
      );
      expect(client.subscriptions.single.approvedRouting, isNull);
      expect(await store.readAsString(), isNot(contains(_identity)));
      await client.setSubscriptionRouting(
        client.subscriptions.single,
        enabled: true,
      );
      await client.shutdown();
      final restored = open();
      await restored.initialize();
      await restored.reconnect();
      expect(connections.single.containsKey('androidAppScope'), isFalse);
      expect(connections.single['settings']['rules'], _approved.rules);
    },
  );

  for (final orphaned in [false, true]) {
    final damage = orphaned ? 'missing approval' : 'empty identities';
    test(
      'cold start refuses $damage without retrying under global rules',
      () async {
        await client.setAndroidSourceApps(_source, 'only', _apps);
        await client.saveSettings({'autoConnect': true});
        await client.shutdown();
        final document = jsonDecode(await store.readAsString());
        final source = document['subscriptions'][0];
        if (orphaned) {
          source.remove('approvedRouting');
        } else {
          source['androidAppScope']['identities'] = {};
        }
        final damaged = jsonEncode(document);
        await store.writeAsString(damaged);
        final restored = open();
        await restored.initialize();
        expect(restored.profiles, isEmpty);
        expect(connections, isEmpty);
        await expectLater(
          restored.saveSettings({'mtu': 1350}),
          throwsFormatException,
        );
        expect(await store.readAsString(), damaged);
      },
    );
  }
}
