import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

import 'fixtures/expanded_subscription_http.dart';

const _a = 'https://feed.invalid/a';
const _b = 'https://feed.invalid/b';
const _same = 'trojan://synthetic@s.invalid:443#Node';
const _other = 'trojan://synthetic@other.invalid:443#Other';
const _rules = RouteProfile('Xray', 'rules', [
  {'type': 'domain', 'action': 'direct', 'value': 'example.org'},
  {'type': 'protocol', 'action': 'proxy', 'value': 'tcp'},
  {'type': 'protocol', 'action': 'proxy', 'value': 'udp'},
]);

void main() {
  test('a removed active row cannot hand its session to another feed with the same URI', () async {
    final path = await Directory.systemTemp.createTemp('velum-active-source-');
    addTearDown(() => path.delete(recursive: true));
    final connects = <String>[];
    var reject = false;
    var acknowledgePrevious = false;
    String? acceptedSource;
    var state = 'disconnected';
    final fingerprint = const Profile(_same, 'Node').fingerprint;
    VelumClient open() {
      final client = VelumClient.android(
        directory: path,
        request: (method, body) async {
          if (method == 'forgetSource') return {'forgotten': true};
          if (method == 'connect') {
            expect(body!['uri'], _same);
            if (reject) throw const FormatException('Rejected');
            final source = body['profileSource'] as String;
            expect(source, matches(RegExp(r'^[a-f0-9]{16}$')));
            if (!acknowledgePrevious) {
              connects.add(body['settings']['routeMode'] as String);
              acceptedSource = source;
            }
            state = 'running';
          }
          return {
            'state': state,
            'mode': 'tun',
            'serviceMode': 'android',
            if (state != 'disconnected') 'activeProfile': fingerprint,
            if (state != 'disconnected') 'activeSource': acceptedSource,
          };
        },
      );
      addTearDown(client.dispose);
      return client;
    }

    var client = open();
    await client.initialize();
    Future<void> serve(String url, String row, Future<void> Function() task) =>
        HttpOverrides.runZoned(
          task,
          createHttpClient: (_) =>
              ExpandedSubscriptionHttp(row, '', [], url: url),
        );
    for (final url in [_a, _b]) {
      await serve(url, _same, () => client.importText(url));
    }
    final a = client.subscriptions.first.id;
    final b = client.subscriptions.last.id;
    client.subscriptions[1] = client.subscriptions.last.copyWith(
      suggestedRouting: _rules,
      replaceSuggestion: true,
    );
    await client.setSubscriptionRouting(
      client.subscriptions.last,
      enabled: true,
    );
    await client.select(1);
    await client.reconnect();
    expect(connects, ['rules']);
    final previous = acceptedSource!;
    expect(
      await File('${path.path}/profiles.json').readAsString(),
      isNot(contains(previous)),
    );
    expect(client.activeProfileMismatch, isFalse);
    await serve(_b, _other, () => client.updateSubscription(b));
    expect(client.profiles[client.selected].subscriptionId, b);
    expect(client.profiles[client.selected].uri, _other);
    expect(client.activeProfileMismatch, isTrue);
    await client.refresh();
    expect(client.activeProfileMismatch, isTrue);
    expect(client.exportBackup(), isNot(contains('androidOwner')));
    expect(client.exportBackup(), isNot(contains(fingerprint)));
    await client.shutdown();
    client = open();
    state = 'reconnecting';
    await client.initialize();
    expect(client.activeProfileMismatch, isTrue);
    state = 'running';
    await client.refresh();
    expect(client.isActiveSubscription(b), isTrue);
    expect(client.isActiveSubscription(a), isFalse);
    await expectLater(client.removeSubscription(b), throwsFormatException);
    reject = true;
    await client.activateProfile(0);
    expect(client.activeProfileMismatch, isTrue);
    expect(client.isActiveSubscription(b), isTrue);
    reject = false;
    // The returned URI alone must not confirm a different provider's rules.
    acknowledgePrevious = true;
    await client.activateProfile(0);
    expect(client.activeProfileMismatch, isTrue);
    expect(client.isActiveSubscription(b), isTrue);
    expect(client.message, contains('не подтвердила смену сервера'));
    acknowledgePrevious = false;
    await client.activateProfile(0);
    expect(connects, ['rules', 'global']);
    expect(acceptedSource, isNot(previous));
    expect(client.activeProfileMismatch, isFalse);
    expect(client.isActiveSubscription(a), isTrue);
    await client.removeSubscription(b);
    expect(client.subscriptions.single.id, a);
  });

  test('an unmarked session cannot migrate to the only remaining provider of its URI', () async {
    final path = await Directory.systemTemp.createTemp('velum-legacy-source-');
    addTearDown(() => path.delete(recursive: true));
    var active = false;
    VelumClient open() {
      final client = VelumClient.android(
        directory: path,
        request: (method, body) async => {
          'state': active ? 'running' : 'disconnected',
          'mode': 'tun',
          'serviceMode': 'android',
          if (active) 'activeProfile': const Profile(_same, 'Node').fingerprint,
        },
      );
      addTearDown(client.dispose);
      return client;
    }

    final first = open();
    await first.initialize();
    for (final (url, link) in [(_a, _other), (_b, _same)]) {
      await HttpOverrides.runZoned(
        () => first.importText(url),
        createHttpClient: (_) => ExpandedSubscriptionHttp(link, '', [], url: url),
      );
    }
    // A changed its link before a cold restore of an older, source-less tunnel.
    await first.select(0);
    await first.shutdown();
    active = true;
    final next = open();
    await next.initialize();
    await next.refresh();
    expect(next.selected, 0);
    expect(next.activeProfileMismatch, isTrue);
    expect(next.usingSubscriptionRouting, isFalse);
    expect(next.isActiveSubscription(next.subscriptions.last.id), isTrue);
  });

  test(
    'cold duplicate stays unconfirmed across polls until an explicit switch',
    () async {
      final path = await Directory.systemTemp.createTemp(
        'velum-cold-duplicate-',
      );
      addTearDown(() => path.delete(recursive: true));
      final fingerprint = const Profile(_same, 'Node').fingerprint;
      var active = false;
      final calls = <String>[];
      VelumClient open() {
        final client = VelumClient.android(
          directory: path,
          request: (method, body) async {
            calls.add(method);
            return {
              'state': active ? 'running' : 'disconnected',
              'mode': 'tun',
              if (active) 'activeProfile': fingerprint,
            };
          },
        );
        addTearDown(client.dispose);
        return client;
      }

      var client = open();
      await client.initialize();
      for (final url in [_a, _b]) {
        await HttpOverrides.runZoned(
          () => client.importText(url),
          createHttpClient: (_) =>
              ExpandedSubscriptionHttp(_same, '', [], url: url),
        );
      }
      await client.shutdown();
      final file = File('${path.path}/profiles.json');
      expect(await file.readAsString(), isNot(contains('androidOwner')));
      final past = DateTime.utc(2001);
      await file.setLastModified(past);
      active = true;
      client = open();
      await client.initialize();
      await client.refresh();
      await client.refresh();
      expect((await file.lastModified()).toUtc(), past);
      expect(client.activeProfileMismatch, isTrue);
      for (final source in client.subscriptions) {
        expect(client.isActiveSubscription(source.id), isTrue);
      }
      // Fail the post-connect rename, after the service accepted the switch.
      await file.rename('${path.path}/before.json');
      await Directory(file.path).create();
      await client.activateProfile(1);
      expect(client.running, isTrue);
      expect(client.selected, 1);
      expect(client.activeProfileMismatch, isFalse);
      expect(
        client.isActiveSubscription(client.subscriptions.first.id),
        isFalse,
      );
      expect(client.isActiveSubscription(client.subscriptions.last.id), isTrue);
      expect(calls.where((method) => method == 'connect'), hasLength(1));
      expect(calls, isNot(contains('disconnect')));
    },
  );
}
