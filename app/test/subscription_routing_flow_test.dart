import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/subscription_routing.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _geo = [
  'geosite:category-ads',
  'geosite:win-spy',
  'geosite:category-ru',
  'geoip:ru',
];

Map<String, dynamic> _server(
  int n, {
  String domain = 'ru',
  String strategy = 'AsIs',
  bool extra = false,
}) => {
  'remarks': 'Server $n',
  'outbounds': [
    {
      'tag': 'proxy',
      'protocol': 'vless',
      'settings': {
        'address': 'server$n.invalid',
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
      },
      'streamSettings': {
        'network': 'tcp',
        'security': 'tls',
        'tlsSettings': {'serverName': 'name$n.invalid'},
      },
    },
    {'tag': 'block', 'protocol': 'blackhole'},
    {'tag': 'direct', 'protocol': 'freedom'},
  ],
  'dns': {
    'servers': ['https://never-fetch.invalid/secret'],
  },
  'routing': {
    'domainStrategy': strategy,
    'rules': [
      {
        'type': 'field',
        'outboundTag': 'block',
        'domain': [_geo[0], _geo[1], if (extra) 'geosite:missing'],
      },
      {
        'type': 'field',
        'outboundTag': 'direct',
        'domain': ['domain:$domain', _geo[2]],
      },
      {
        'type': 'field',
        'outboundTag': 'direct',
        'ip': [_geo[3]],
      },
      {'type': 'field', 'outboundTag': 'proxy', 'network': 'tcp,udp'},
    ],
  },
};

void main() {
  late Directory path;
  late VelumClient client;
  late String plain, full;
  final reads = <String>[];
  final installed = <String>{};
  final previous = <String>{};
  final attempts = <String>[];
  final connects = <Map<String, dynamic>>[];
  String? failure;
  Completer<void>? barrier;
  Completer<void>? reached;

  VelumClient open({bool desktop = false}) {
    Future<Map<String, dynamic>> request(
      String method,
      Map<String, dynamic>? body,
    ) async {
      if (!desktop && method == 'forgetSource') return {'forgotten': true};
      if (method == 'geodata') {
        if (body != null) {
          final id = body['id'] as String;
          expect(body, {'id': id});
          expect(_geo, contains(id));
          attempts.add(id);
          if (reached != null && !reached!.isCompleted) reached!.complete();
          if (barrier != null) await barrier!.future;
          if (id == failure) return {'error': 'integrity'};
          previous.remove(id);
          installed.add(id);
        }
        return {
          'entries': [
            for (final id in [..._geo, 'geoip:other'])
              {
                'id': id,
                'count': 4,
                'size': 6,
                'version': 'd' * 40,
                'sha256': 'a' * 64,
                'installed': installed.contains(id),
                if (previous.contains(id)) ...{
                  'updateAvailable': true,
                  'installedVersion': 'c' * 40,
                  'installedSha256': 'b' * 64,
                },
              },
          ],
        };
      }
      if (method == 'connect') connects.add(body!);
      return {
        'state': 'disconnected',
        if (desktop) ...{
          'profileSourceSupported': true,
          'activeRuleDigest': '',
          'connectionPending': false,
        },
      };
    }

    final c = desktop
        ? VelumClient(
            directory: path,
            daemonRequest: request,
            proxyManager: UnsupportedSystemProxyManager(
              configDirectory: path,
              reason: 'Isolated test',
            ),
          )
        : VelumClient.android(directory: path, request: request);
    c.state = 'disconnected';
    addTearDown(c.dispose);
    return c;
  }

  Future<T> run<T>(Future<T> Function() task) => HttpOverrides.runZoned(
    task,
    createHttpClient: (_) => ExpandedSubscriptionHttp(plain, full, reads),
  );
  Future<void> add() => run(() => client.importText(subscriptionTestUrl));
  Subscription source() => client.subscriptions.single;
  Future<void> refresh() => run(() => client.updateSubscription(source().id));
  Future<void> accept() =>
      client.setSubscriptionRouting(source(), enabled: true);
  Future<void> finish() => client.prepareSubscriptionGeo(source());

  setUp(() async {
    path = await Directory.systemTemp.createTemp('velum-provider-route-');
    addTearDown(() => path.delete(recursive: true));
    reads.clear();
    installed.clear();
    previous.clear();
    attempts.clear();
    connects.clear();
    barrier = reached = null;
    failure = null;
    client = open();
    full = jsonEncode([_server(1), _server(2)]);
    final first = parseSubscription(full, fullXray: true).profiles.first;
    plain = base64.encode(utf8.encode(first.uri));
  });

  test(
    'desktop discovery offers rules but does not apply or import DNS',
    () async {
      client = VelumClient(
        directory: path,
        daemonRequest: (_, _) => fail('Unexpected desktop daemon request'),
      );
      addTearDown(client.dispose);
      final settings = jsonEncode(client.settings);
      await add();
      expect(reads, ['compact', 'full']);
      expect(client.profiles, hasLength(2));
      expect(source().fullXray, isTrue);
      expect(source().suggestedRouting, isNotNull);
      expect(source().approvedRouting, isNull);
      expect(jsonEncode(client.settings), settings);
      expect(client.exportBackup(), isNot(contains('never-fetch.invalid')));
    },
  );

  test('manual import before desktop startup stages Geo exactly once', () async {
    client = open(desktop: true)..state = 'offline';
    await add();
    expect(attempts, isEmpty);
    expect(source().suggestedRouting, isNotNull);
    expect(source().approvedRouting, isNull);
    reached = Completer<void>();
    barrier = Completer<void>();
    await client.refresh();
    await reached!.future;
    await client.refresh();
    expect(attempts, [_geo.first]);
    barrier!.complete();
    await finish();
    expect(attempts, _geo);
    expect(installed, _geo.toSet());
    expect(source().approvedRouting, isNull);
    expect(connects, isEmpty);
    installed.clear();
    await client.refresh();
    expect(client.preparingSubscriptionGeo(source().id), isFalse);
    expect(attempts, _geo);
  });

  test('removing an offline import discards deferred Geo consent', () async {
    client = open(desktop: true)..state = 'offline';
    await add();
    final old = source();
    await client.removeSubscription(old.id);
    // A replacement with the same ID is still a different local revision.
    client.subscriptions.add(old.copyWith(title: 'New source'));
    await client.refresh();
    expect(client.preparingSubscriptionGeo(old.id), isFalse);
    expect(attempts, isEmpty);
  });

  test(
    'desktop backup cannot reconnect with a different direct policy on restart',
    () async {
      client = open(desktop: true);
      await client.refresh();
      await add();
      await finish();
      await accept();
      client.exclusions = 'global.invalid';
      await client.saveSettings({'autoConnect': true});
      final original = source().approvedRouting!;
      final backup = client.exportBackup();
      expect(jsonDecode(backup)['settings']['autoConnect'], isTrue);
      await client.restoreBackup(backup);
      expect(source().approvedRouting, isNull);
      expect(source().suggestedRouting!.rules, original.rules);
      await client.shutdown();

      client = open(desktop: true);
      await client.initialize();
      expect(connects, isEmpty);
      expect(client.settings['autoConnect'], isFalse);
      expect(client.exclusions, 'global.invalid');
      expect(client.profiles, hasLength(2));
      await accept();
      await client.saveSettings({'autoConnect': true});
      await client.shutdown();

      client = open(desktop: true);
      await client.initialize();
      expect(connects.single['exclusions'], isEmpty);
      expect(connects.single['settings']['rules'], original.rules);
    },
  );

  test('desktop import stages known Geo bases, waits for consent and isolates rules', () async {
    client = open(desktop: true);
    await client.refresh();
    expect(client.supportsSubscriptionRouting, isTrue);
    final before = jsonEncode(client.settings);
    reached = Completer<void>();
    await add();
    await reached!.future;
    await finish();
    expect(attempts, _geo);
    expect(installed, _geo.toSet());
    expect(source().approvedRouting, isNull);
    expect(connects, isEmpty);
    await accept();
    expect(source().approvedRouting?.rules, source().suggestedRouting!.rules);
    expect(jsonEncode(client.settings), before);
    await client.reconnect();
    expect(
      connects.single['settings']['rules'],
      source().approvedRouting!.rules,
    );
    expect(connects.single['exclusions'], isEmpty);
    expect(
      connects.single['profileSource'],
      matches(RegExp(r'^[0-9a-f]{16}$')),
    );
    expect(jsonEncode(connects), isNot(contains('never-fetch.invalid')));
  });

  test(
    'automatic preparation and retry never update an installed revision',
    () async {
      installed.add(_geo.first);
      previous.add(_geo.first);
      reached = Completer<void>();
      barrier = Completer<void>();
      await add();
      await reached!.future;
      final joined = finish();
      barrier!.complete();
      await joined;
      expect(attempts, _geo.skip(1));
      expect(previous, {_geo.first});
      expect(client.subscriptionGeoError(source().id), isEmpty);
      expect(client.settings['geoAutoUpdate'], isFalse);
      await accept();
      expect(previous, {_geo.first});
      installed.remove(_geo.last);
      await finish();
      expect(attempts, [..._geo.skip(1), _geo.last]);
      expect(previous, {_geo.first});
    },
  );

  test('a cancelled job cannot discard a new retry for the very same rules', () async {
    final sub = Subscription(
      id: 'one',
      title: 'Source',
      url: 'https://test.invalid/source',
      suggestedRouting: RouteProfile('Xray', 'rules', [
        {'action': 'block', 'type': 'geosite', 'value': 'unknown'},
      ]),
    );
    final started = Completer<void>();
    final release = Completer<void>();
    final retry = Completer<void>();
    var loads = 0;
    final queue = SubscriptionGeoQueue(
      current: (_) => sub,
      entries: () => const [],
      changed: () {},
      load: ({String? install}) async {
        expect(install, isNull);
        if (++loads == 1) {
          started.complete();
          await release.future;
          throw const FormatException('obsolete');
        }
        await retry.future;
      },
    );
    final first = queue.prepare(sub, automatic: true);
    await started.future;
    queue.clear();
    final next = queue.prepare(sub, automatic: false);
    release.complete();
    await first;
    expect(queue.busy(sub.id), isTrue);
    expect(queue.error(sub.id), isEmpty);
    retry.complete();
    await next;
    expect(loads, 2);
    expect(queue.busy(sub.id), isFalse);
    expect(queue.error(sub.id), contains('каталоге'));
  });

  test('pasted feed auto-fetches only trusted IDs, uses rules only after consent for this source', () async {
    reached = Completer<void>();
    barrier = Completer<void>();
    await add();
    await reached!.future;
    expect(client.preparingSubscriptionGeo(source().id), isTrue);
    final joins = [finish(), finish()];
    barrier!.complete();
    await Future.wait(joins);
    expect(reads, ['compact', 'full']);
    expect(attempts, _geo);
    expect(client.subscriptionGeoError(source().id), isEmpty);
    expect(source().approvedRouting, isNull);
    expect(source().suggestedRouting!.rules, hasLength(7));
    expect(client.exportBackup(), isNot(contains('never-fetch')));
    client.exclusions = 'old.invalid';
    await client.reconnect();
    expect(connects.single['settings']['routeMode'], 'global');
    await accept();
    final selected = source().approvedRouting!;
    expect(client.settings['routeMode'], 'global');
    await client.reconnect();
    expect(connects.last['settings']['routeMode'], 'rules');
    expect(connects.last['settings']['rules'], selected.rules);
    expect(connects.last['exclusions'], isEmpty);
    expect(connects.last['settings']['directDns'], 'local');
    expect(client.exclusions, 'old.invalid');
    await client.importText('socks5://other.invalid:8888');
    await client.select(client.profiles.length - 1);
    await client.reconnect();
    expect(connects.last['settings']['routeMode'], 'global');
    expect(connects.last['exclusions'], ['old.invalid']);
    await client.select(0);
    await client.shutdown();
    client = open();
    await client.initialize();
    expect(source().approvedRouting!.rules, selected.rules);
    await client.reconnect();
    expect(connects.last['settings']['rules'], selected.rules);
    final backup = client.exportBackup();
    await client.restoreBackup(backup);
    expect(source().approvedRouting, isNull);
    expect(source().suggestedRouting!.rules, selected.rules);
  });

  test(
    'an integrity failure keeps profiles and blocks approval until retry',
    () async {
      failure = _geo[1];
      await add();
      await finish();
      expect(client.profiles, hasLength(2));
      expect(client.subscriptionGeoError(source().id), isNotEmpty);
      await expectLater(accept(), throwsFormatException);
      expect(source().approvedRouting, isNull);
      failure = null;
      await finish();
      await accept();
      expect(attempts.where((e) => e == _geo[0]), hasLength(1));
      expect(source().approvedRouting, isNotNull);
      expect(client.subscriptionGeoError(source().id), isEmpty);
      installed.remove(_geo[2]);
      await client.reconnect();
      expect(connects, isEmpty);
      expect(client.message, isNotEmpty);
      await client.setSubscriptionRouting(source(), enabled: false);
      expect(source().approvedRouting, isNull);
    },
  );

  test(
    'changed or unsupported proposals cannot replace an approved direct policy',
    () async {
      await add();
      await finish();
      await accept();
      final before = source();
      final frozen = before.approvedRouting!.rules;
      full = jsonEncode([_server(1, domain: 'su'), _server(2, domain: 'su')]);
      await refresh();
      await finish();
      expect(source().suggestedRouting!.rules, isNot(frozen));
      expect(source().approvedRouting!.rules, frozen);
      await expectLater(
        client.setSubscriptionRouting(before, enabled: true),
        throwsFormatException,
      );
      await client.reconnect();
      expect(connects.last['settings']['rules'], frozen);
      full = jsonEncode([_server(1), _server(2, strategy: 'IPIfNonMatch')]);
      await refresh();
      await finish();
      expect(source().unsupportedRouting, isTrue);
      expect(source().suggestedRouting, isNull);
      await expectLater(accept(), throwsFormatException);
      expect(source().approvedRouting!.rules, frozen);
      expect(attempts, _geo);
    },
  );

  test(
    'unknown dataset never authorizes a download or a partial route',
    () async {
      full = jsonEncode([_server(1, extra: true), _server(2, extra: true)]);
      await add();
      await finish();
      expect(attempts, _geo);
      expect(client.subscriptionGeoError(source().id), contains('каталоге'));
      await expectLater(accept(), throwsFormatException);
      expect(source().approvedRouting, isNull);
    },
  );

  test('removal while loading stops subsequent requests and cannot revive the source', () async {
    reached = Completer<void>();
    barrier = Completer<void>();
    await add();
    await reached!.future;
    final id = source().id;
    final pending = finish();
    await client.removeSubscription(id);
    barrier!.complete();
    await pending;
    expect(attempts, [_geo.first]);
    expect(client.subscriptions, isEmpty);
    expect(client.preparingSubscriptionGeo(id), isFalse);
    expect(client.subscriptionGeoError(id), isEmpty);
  });
}
