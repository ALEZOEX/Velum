import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _id = '00000000-0000-4000-8000-000000000001';
String _link(int i, String options) =>
    'vless://$_id@edge.invalid:443?security=tls&sni=front-$i.invalid$options#Node-$i';

final _compact = base64.encode(
  utf8.encode(
    [
      _link(0, ''),
      _link(1, '&type=tcp&headerType=none'),
      _link(2, '&headerType=none'),
      _link(3, '&encryption=none&type=tcp'),
    ].join('\n'),
  ),
);

final _full = jsonEncode({
  'outbounds': [
    for (var i = 180; i >= 0; i--)
      {
        'tag': 'Node-$i',
        'protocol': 'vless',
        'settings': {'address': 'edge.invalid', 'port': 443, 'id': _id},
        'streamSettings': {
          'security': 'tls',
          'tlsSettings': {'serverName': 'front-$i.invalid'},
        },
      },
    {'tag': 'direct', 'protocol': 'freedom'},
  ],
  'routing': {
    'balancers': [
      {
        'tag': 'auto',
        'selector': ['Node-'],
        'strategy': {'type': 'leastPing'},
      },
    ],
    'rules': [
      {
        'type': 'field',
        'outboundTag': 'direct',
        'domain': ['domain:example.invalid'],
      },
      {'type': 'field', 'balancerTag': 'auto', 'network': 'tcp,udp'},
    ],
  },
});

class _HeaderFeed extends ExpandedSubscriptionHttp {
  _HeaderFeed(String body, List<String> calls, this.responseHeaders, String url)
    : super(body, _full, calls, url: url);

  @override
  final Map<String, String> responseHeaders;
}

Future<VelumClient> _feedClient(bool android) async {
  final dir = await Directory.systemTemp.createTemp('velum-preamble-');
  addTearDown(() => dir.delete(recursive: true));
  final client = android
      ? VelumClient.android(
          directory: dir,
          request: (_, _) => fail('Unexpected service call'),
        )
      : VelumClient(
          directory: dir,
          daemonRequest: (_, _) => fail('Unexpected daemon call'),
        );
  addTearDown(client.dispose);
  return client;
}

void main() {
  final links = utf8.decode(base64.decode(_compact));
  final title = 'base64:${base64.encode(utf8.encode('Квант'))}';
  final announcement = 'base64:${base64.encode(utf8.encode('Новости'))}';
  final preamble = [
    '#profile-title: $title',
    '#profile-update-interval: 12',
    '#subscription-userinfo: upload=1; download=2; total=100',
    '#announce: $announcement',
  ].join('\n');

  for (final android in [true, false]) {
    for (final encoded in [false, true]) {
      test(
        'body metadata survives Xray discovery (encoded=$encoded, android=$android)',
        () async {
          final client = await _feedClient(android);
          final calls = <String>[];
          final plain = '$preamble\n$links';
          final body = encoded ? base64.encode(utf8.encode(plain)) : plain;
          await HttpOverrides.runZoned(
            () async {
              await client.importText(subscriptionTestUrl);
              expect(calls, ['compact', 'full']);
              final source = client.subscriptions.single;
              expect(source.url, subscriptionTestUrl);
              expect(source.title, 'Квант');
              expect(source.intervalMinutes, 720);
              expect(source.upload, 1);
              expect(source.download, 2);
              expect(source.total, 100);
              expect(source.announceText, announcement);
              expect(source.fullXray, isTrue);
              expect(client.profiles, hasLength(181));
              expect(client.providerAutoCandidates(source), hasLength(181));
              await client.updateSubscription(source.id);
              expect(calls, ['compact', 'full', 'full']);
              expect(client.subscriptions.single.title, 'Квант');
              expect(client.subscriptions.single.fullXray, isTrue);
            },
            createHttpClient: (_) =>
                ExpandedSubscriptionHttp(body, _full, calls, title: false),
          );
        },
      );
    }

    test('HTTP metadata wins over body fields (android=$android)', () async {
      final client = await _feedClient(android);
      final calls = <String>[];
      await HttpOverrides.runZoned(
        () => client.importText(subscriptionTestUrl),
        createHttpClient: (_) => _HeaderFeed('$preamble\n$links', calls, {
          'profile-title': 'Primary',
          'subscription-userinfo': 'upload=8; download=9; total=200',
        }, subscriptionTestUrl),
      );
      expect(calls, ['compact', 'full']);
      final source = client.subscriptions.single;
      expect(source.title, 'Primary');
      expect(source.upload, 8);
      expect(source.download, 9);
      expect(source.total, 200);
    });

    for (final (label, body, url) in [
      ('generic comment', '# Subscription\n$links', subscriptionTestUrl),
      ('late title', '$links\n#profile-title: $title', subscriptionTestUrl),
      (
        'conflicting titles',
        '#profile-title: Other\n$preamble\n$links',
        subscriptionTestUrl,
      ),
      ('query', '$preamble\n$links', '$subscriptionTestUrl?token=test'),
    ]) {
      test('$label keeps compact servers (android=$android)', () async {
        final client = await _feedClient(android);
        final calls = <String>[];
        await HttpOverrides.runZoned(
          () => client.importText(url),
          createHttpClient: (_) =>
              ExpandedSubscriptionHttp(body, _full, calls, title: false, url: url),
        );
        expect(calls, ['compact']);
        expect(client.subscriptions.single.fullXray, isFalse);
        expect(
          client.profiles.map((profile) => profile.sni),
          unorderedEquals(List.generate(4, (i) => 'front-$i.invalid')),
        );
      });
    }
  }

  for (final android in [true, false]) {
    test(
      'same-size Xray adds Auto only after matching every standalone server (android=$android)',
      () async {
        final dir = await Directory.systemTemp.createTemp('velum-joined-');
        addTearDown(() => dir.delete(recursive: true));
        final client = android
            ? VelumClient.android(
                directory: dir,
                request: (_, _) => fail('Unexpected platform call'),
              )
            : VelumClient(
                directory: dir,
                daemonRequest: (_, _) => fail('Unexpected daemon call'),
              );
        addTearDown(client.dispose);
        final calls = <String>[];
        final group = jsonDecode(_full) as Map<String, dynamic>;
        final nodes = (group['outbounds'] as List).cast<Map<String, dynamic>>();
        final four = nodes
            .where((node) => node['protocol'] == 'vless')
            .toList()
            .reversed
            .take(4)
            .toList();
        group['remarks'] = 'Quantum | Авто';
        group['outbounds'] = [four[1], four[3], nodes.last];
        final complete = jsonEncode([
          group,
          for (final n in four) {...n, 'remarks': n['tag']},
        ]);
        var reply = complete.replaceAll('front-1.invalid', 'changed.invalid');
        await HttpOverrides.runZoned(
          () async {
            await client.importText(subscriptionTestUrl);
            expect(client.subscriptions.single.fullXray, isFalse);
            expect(client.subscriptions.single.autoTransports, isEmpty);
            await client.select(2);
            await client.toggleFavorite(2);
            reply = complete.replaceFirst('leastPing', 'random');
            final id = client.subscriptions.single.id;
            await client.updateSubscription(id);
            expect(client.subscriptions.single.fullXray, isFalse);
            reply = complete;
            await client.updateSubscription(id);
          },
          createHttpClient: (_) =>
              ExpandedSubscriptionHttp(_compact, reply, calls, title: true),
        );
        expect(calls, [
          'compact',
          'full',
          'compact',
          'full',
          'compact',
          'full',
        ]);
        final source = client.subscriptions.single;
        expect(source.fullXray, isTrue);
        expect(source.autoTitle, 'Quantum | Авто');
        expect(client.profiles, hasLength(4));
        expect(client.profiles[client.selected].favorite, isTrue);
        expect(client.profiles[client.selected].sni, 'front-2.invalid');
        expect(
          client.providerAutoCandidates(source).map((p) => p.sni),
          unorderedEquals(['front-1.invalid', 'front-3.invalid']),
        );
        expect(source.approvedRouting, isNull);
      },
    );
  }

  final aliases = base64.encode(
    utf8.encode(
      [
        _link(0, '&flow=').replaceFirst('sni=', 'server_name='),
        _link(1, '&type=tcp').replaceFirst('sni=', 'PEER='),
        _link(2, '&headerType=none').replaceFirst('sni=', 'serverName='),
        _link(3, '&encryption=none').replaceFirst('sni=', 'SNI='),
      ].join('\n'),
    ),
  );

  for (final (variant, compact) in [
    ('defaults', _compact),
    ('aliases', aliases),
  ]) {
    for (final android in [true, false]) {
      test(
        'implicit TCP $variant refresh preserves selection and discovers Auto (android=$android)',
        () async {
          final dir = await Directory.systemTemp.createTemp('velum-tcp-');
          addTearDown(() => dir.delete(recursive: true));
          final client = android
              ? VelumClient.android(
                  directory: dir,
                  request: (_, _) => fail('Unexpected platform call'),
                )
              : VelumClient(
                  directory: dir,
                  daemonRequest: (_, _) => fail('Unexpected daemon call'),
                );
          addTearDown(client.dispose);
          final calls = <String>[];
          var named = false;
          await HttpOverrides.runZoned(
            () async {
              await client.importText(subscriptionTestUrl);
              expect(client.profiles, hasLength(4));
              await client.select(2);
              await client.toggleFavorite(2);
              await client.rename(2, 'Home');
              named = true;
              await client.updateSubscription(client.subscriptions.single.id);
            },
            createHttpClient: (_) =>
                ExpandedSubscriptionHttp(compact, _full, calls, title: named),
          );
          expect(calls, ['compact', 'compact', 'full']);
          final source = client.subscriptions.single;
          expect(source.fullXray, isTrue);
          expect(client.profiles, hasLength(181));
          final selected = client.profiles[client.selected];
          expect(selected.name, 'Home');
          expect(selected.sni, 'front-2.invalid');
          expect(
            client.profiles.where((p) => p.favorite).single,
            same(selected),
          );
          expect(
            client.providerAutoCandidates(source).map((p) => p.sni),
            unorderedEquals(List.generate(181, (i) => 'front-$i.invalid')),
          );
          expect(source.suggestedRouting?.rules.first['action'], 'direct');
          expect(source.approvedRouting, isNull);
        },
      );
      test(
        'a hidden TCP server ($variant) stays out of Auto across a change at the original URL (android=$android)',
        () async {
          final dir = await Directory.systemTemp.createTemp(
            'velum-tcp-hidden-',
          );
          addTearDown(() => dir.delete(recursive: true));
          final c = android
              ? VelumClient.android(
                  directory: dir,
                  request: (_, _) => fail('Unexpected service call'),
                )
              : VelumClient(
                  directory: dir,
                  daemonRequest: (_, _) => fail('Unexpected service call'),
                );
          c.state = 'disconnected';
          addTearDown(c.dispose);
          var body = compact;
          await HttpOverrides.runZoned(() async {
            await c.importText(subscriptionTestUrl);
            final id = c.subscriptions.single.id;
            await c.select(2);
            await c.hideSubscriptionProfile(c.profiles.first);
            expect(c.profiles, hasLength(3));
            body = _full;
            await c.updateSubscription(id);
            final source = c.subscriptions.single;
            expect(c.profiles, hasLength(180));
            expect(c.profiles[c.selected].sni, 'front-2.invalid');
            expect(c.providerAutoCandidates(source), hasLength(180));
            expect(
              c.profiles.map((p) => p.sni),
              isNot(contains('front-0.invalid')),
            );
            await c.resetHiddenServers(source);
            await c.updateSubscription(id);
            expect(c.profiles, hasLength(181));
            expect(
              c.providerAutoCandidates(c.subscriptions.single),
              hasLength(181),
            );
          }, createHttpClient: (_) => SubscriptionHttp(body));
        },
      );
    }
  }
  test(
    'live discovery preserves the active URI inside provider Auto',
    () async {
      final dir = await Directory.systemTemp.createTemp('velum-tcp-live-');
      addTearDown(() => dir.delete(recursive: true));
      final c = VelumClient(
        directory: dir,
        daemonRequest: (_, _) => fail('Unexpected daemon call'),
      );
      addTearDown(c.dispose);
      var body = _compact;
      await HttpOverrides.runZoned(() async {
        await c.importText(subscriptionTestUrl);
        final active = c.profiles.first;
        c.state = 'running';
        c.status['activeProfile'] = active.fingerprint;
        body = _full;
        for (final state in ['running', 'running', 'disconnected']) {
          c.state = state;
          if (state == 'disconnected') c.status.clear();
          await c.updateSubscription(c.subscriptions.single.id);
          final current = c.profiles[c.selected];
          if (state == 'running') {
            expect(current.uri, active.uri);
            expect(c.activeProfileMismatch, isFalse);
          } else {
            expect(current.uri, isNot(active.uri));
          }
          final candidates = c.providerAutoCandidates(c.subscriptions.single);
          expect(candidates, contains(same(current)));
          expect(candidates, hasLength(181));
        }
      }, createHttpClient: (_) => SubscriptionHttp(body));
    },
  );

  test(
    'legacy hidden rows cannot silently return after a format change',
    () async {
      final dir = await Directory.systemTemp.createTemp('velum-tcp-legacy-');
      addTearDown(() => dir.delete(recursive: true));
      final c = VelumClient.android(
        directory: dir,
        request: (_, _) => fail('Unexpected service call'),
      )..state = 'disconnected';
      addTearDown(c.dispose);
      var body = _compact;
      await HttpOverrides.runZoned(() async {
        await c.importText(subscriptionTestUrl);
        final old = c.profiles[1];
        await c.hideSubscriptionProfile(old);
        final source = c.subscriptions.single;
        expect(old.hiddenProviderDigest, isNot(old.providerDigest));
        c.subscriptions[0] = source.copyWith(
          hiddenServers: {old.providerDigest},
        );
        await c.updateSubscription(source.id);
        expect(c.profiles.map((p) => p.sni), isNot(contains(old.sni)));
        body = _full;
        await expectLater(
          c.updateSubscription(source.id),
          throwsFormatException,
        );
        expect(c.profiles, hasLength(3));
        expect(c.subscriptions.single.hiddenServers, {old.providerDigest});
        expect(c.profiles.map((p) => p.sni), isNot(contains(old.sni)));
        await c.resetHiddenServers(c.subscriptions.single);
        await c.updateSubscription(source.id);
        expect(c.profiles, hasLength(181));
      }, createHttpClient: (_) => SubscriptionHttp(body));
    },
  );

  test('two labels for the live node still count once and a removed member stays out', () async {
    final dir = await Directory.systemTemp.createTemp('velum-tcp-label-');
    addTearDown(() => dir.delete(recursive: true));
    final c = VelumClient(
      directory: dir,
      daemonRequest: (_, _) => fail('Unexpected daemon call'),
    );
    addTearDown(c.dispose);
    var body = [
      _link(0, ''),
      _link(0, '').replaceFirst('#Node-0', '#Alias'),
      _link(1, ''),
    ].join('\n');
    await HttpOverrides.runZoned(() async {
      await c.importText(subscriptionTestUrl);
      final id = c.subscriptions.single.id;
      final active = c.profiles.first;
      c.state = 'running';
      c.status['activeProfile'] = active.fingerprint;
      final group = jsonDecode(_full) as Map<String, dynamic>;
      final nodes = group['outbounds'] as List;
      group['outbounds'] = [nodes[179], nodes[180], nodes.last];
      final other = {...nodes[180] as Map, 'tag': 'Alias'};
      String encode() => jsonEncode([group, nodes[179], other, nodes[180]]);
      body = encode();
      await c.updateSubscription(id);
      final members = c.providerAutoCandidates(c.subscriptions.single);
      expect(members, hasLength(2));
      expect(members, contains(same(active)));
      expect(c.profiles, hasLength(3));
      group['routing']['balancers'][0]['selector'] = ['Node-1'];
      body = encode();
      await c.updateSubscription(id);
      expect(
        c.providerAutoCandidates(c.subscriptions.single).single.sni,
        'front-1.invalid',
      );
      expect(c.profiles[c.selected].uri, active.uri);
    }, createHttpClient: (_) => SubscriptionHttp(body));
  });

  for (final android in [true, false]) {
    test(
      'a negotiated full response can carry Base64 JSON but never a replacement link list (android=$android)',
      () async {
        final dir = await Directory.systemTemp.createTemp('velum-tcp-base64-');
        addTearDown(() => dir.delete(recursive: true));
        final c = android
            ? VelumClient.android(
                directory: dir,
                request: (_, _) => fail('Unexpected service call'),
              )
            : VelumClient(
                directory: dir,
                daemonRequest: (_, _) => fail('Unexpected daemon call'),
              );
        addTearDown(c.dispose);
        final calls = <String>[];
        final full = base64.encode(utf8.encode(_full));
        var body = full;
        await HttpOverrides.runZoned(
          () async {
            await c.importText(subscriptionTestUrl);
            final s = c.subscriptions.single;
            expect(s.importFormat, SubscriptionFormat.encodedXray);
            expect(s.fullXray, isTrue);
            expect(c.providerAutoCandidates(s), hasLength(181));
            expect(s.suggestedRouting?.rules.first['action'], 'direct');
            expect(s.approvedRouting, isNull);
            final before = c.profiles.map((p) => p.fingerprint).toList();
            body = _compact;
            await expectLater(
              c.updateSubscription(s.id),
              throwsFormatException,
            );
            expect(c.profiles.map((p) => p.fingerprint), before);
            body = full;
            await c.updateSubscription(s.id);
            expect(c.subscriptions.single.error, isEmpty);
            expect(c.profiles.map((p) => p.fingerprint), before);
            expect(calls, ['compact', 'full', 'full', 'full']);
          },
          createHttpClient: (_) =>
              ExpandedSubscriptionHttp(_compact, body, calls, title: true),
        );
      },
    );
  }

  test('TCP defaults do not relax stored identity or ambiguous fields', () {
    String? key(String options) => vlessSubscriptionIdentity(
      _link(0, options),
      compareXrayDefaults: true,
    )?.$1;
    expect(
      vlessSubscriptionIdentity(_link(0, '')),
      isNot(vlessSubscriptionIdentity(_link(0, '&type=tcp'))),
    );
    for (final options in [
      '&type=tcp&type=tcp',
      '&headerType=none&headerType=none',
      '&sni=other.invalid',
    ]) {
      expect(key(options), isNull, reason: options);
    }
    for (final options in [
      '&type=grpc',
      '&type=xhttp',
      '&type=ws',
      '&headerType=http',
    ]) {
      expect(key(options), isNot(key('&type=tcp')), reason: options);
    }
    expect(key('&type=xhttp&headerType=none'), isNot(key('&type=xhttp')));
  });
}
