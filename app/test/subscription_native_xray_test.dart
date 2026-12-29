import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_parse.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';
import 'fixtures/subscription_tls.dart';

Map<String, dynamic> _node(int id, String tag) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': 'edge.invalid',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'network': id.isEven ? 'tcp' : 'xhttp',
    'security': 'tls',
    'tlsSettings': {'serverName': 'name$id.invalid'},
    if (id.isOdd) 'xhttpSettings': {'path': '/edge/$id'},
  },
};

Map<String, dynamic> _profile(int? id, {bool large = false}) => {
  'remarks': id == null ? 'Quantum | Авто' : 'Node $id',
  'outbounds': [
    if (id == null)
      for (var n = 0; n < 185; n++) _node(n, 'member-$n')
    else
      _node(id, 'proxy'),
    {'tag': 'direct', 'protocol': 'freedom'},
  ],
  'inbounds': [
    {'listen': '0.0.0.0', 'port': 8090},
  ],
  'dns': {
    'servers': ['https://untrusted.invalid/dns'],
  },
  if (large) 'log': {'access': 'ignored-' * 790},
  if (id == null)
    'burstObservatory': {
      'subjectSelector': ['member-'],
      'pingConfig': {'destination': 'https://untrusted.invalid/probe'},
    },
  'routing': {
    if (id == null)
      'balancers': [
        {
          'tag': 'provider',
          'selector': ['member-'],
          'strategy': {'type': 'leastPing'},
        },
      ],
    'rules': [
      {
        'type': 'field',
        'outboundTag': 'direct',
        'domain': ['domain:example.invalid'],
      },
      {
        'type': 'field',
        if (id == null) 'balancerTag': 'provider' else 'outboundTag': 'proxy',
        'network': ['tcp', 'udp'],
      },
    ],
  },
};

String _all({bool large = false}) => jsonEncode([
  _profile(null),
  for (var n = 0; n < 187; n++) _profile(n, large: large),
]);

void main() {
  for (final encoded in [false, true]) {
    test(
      'original HTTPS format change cannot drop a selected link (Base64=$encoded)',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'velum-provider-switch-',
        );
        addTearDown(() => dir.delete(recursive: true));
        final c = VelumClient.android(
          directory: dir,
          request: (_, _) => fail('Unexpected service call'),
        );
        addTearDown(c.dispose);
        String encode(String text) =>
            encoded ? base64.encode(utf8.encode(text)) : text;
        final full = jsonEncode([_profile(0), _profile(1)]);
        final links = parseSubscription(
          full,
          fullXray: true,
        ).profiles.map((p) => p.uri).join('\n');
        var reply = encode(links);
        final calls = <String>[];
        await HttpOverrides.runZoned(() async {
          await c.importText(subscriptionTestUrl);
          final id = c.subscriptions.single.id;
          await c.select(1);
          await c.toggleFavorite(1);
          await c.configureSubscription(
            id,
            autoUpdate: true,
            intervalMinutes: 15,
          );
          final stamp = c.subscriptions.single.lastUpdated!;
          final before = c.profiles[c.selected].id;
          reply = encode(full.replaceFirst('name1.invalid', 'changed.invalid'));
          await c.checkSubscriptionUpdates(
            now: stamp.add(const Duration(hours: 1)),
          );
          expect(c.subscriptions.single.error, contains('сохранённые серверы'));
          await expectLater(c.updateSubscription(id), throwsFormatException);
          await expectLater(
            c.importText(subscriptionTestUrl),
            throwsFormatException,
          );
          expect(c.subscriptions.single.lastUpdated, stamp);
          expect(c.profiles[c.selected].id, before);
          expect(c.profiles[c.selected].favorite, isTrue);
          expect(c.profiles[c.selected].sni, 'name1.invalid');
          reply = encode(full);
          await c.updateSubscription(id);
          expect(c.subscriptions.single.error, isEmpty);
          expect(c.profiles[c.selected].favorite, isTrue);
          expect(c.profiles[c.selected].sni, 'name1.invalid');
          expect(c.subscriptions.single.suggestedRouting, isNotNull);
          expect(c.subscriptions.single.approvedRouting, isNull);
          expect(calls, hasLength(5));
        }, createHttpClient: (_) => SubscriptionHttp(reply, calls));
      },
    );
  }

  test(
    'a group with only hidden members must not displace a usable Auto group',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'velum-provider-hidden-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final c = VelumClient.android(
        directory: dir,
        request: (_, _) => fail('Unexpected service call'),
      );
      addTearDown(c.dispose);
      String group(int member) => jsonEncode([
        {
          ..._profile(null),
          'outbounds': [
            _node(member, 'member-$member'),
            {'tag': 'direct', 'protocol': 'freedom'},
          ],
        },
        _profile(0),
        _profile(1),
      ]);
      c.state = 'disconnected';
      var reply = group(0);
      await HttpOverrides.runZoned(() async {
        await c.importText(subscriptionTestUrl);
        final id = c.subscriptions.single.id;
        await c.hideSubscriptionProfile(c.profiles.last);
        expect(c.profiles, hasLength(1));
        expect(
          c.providerAutoCandidates(c.subscriptions.single).single.sni,
          'name0.invalid',
        );
        // Both payloads declare a valid group. Only the first has a visible member.
        reply = group(1);
        await expectLater(c.updateSubscription(id), throwsFormatException);
        await expectLater(
          c.importText(subscriptionTestUrl),
          throwsFormatException,
        );
        expect(c.profiles.single.sni, 'name0.invalid');
        final review = await c.previewSubscription(c.subscriptions.single);
        expect(review.hidden, 1);
        expect(review.shrinks, isFalse);
        expect(review.removesAuto, isTrue);
        expect(
          c.providerAutoCandidates(c.subscriptions.single).single.sni,
          'name0.invalid',
        );
        await review.apply();
        expect(c.providerAutoCandidates(c.subscriptions.single), isEmpty);
        expect(c.profiles.single.sni, 'name0.invalid');
        await c.updateSubscription(id);
        expect(c.subscriptions.single.error, isEmpty);
        await c.resetHiddenServers(c.subscriptions.single);
        await c.updateSubscription(id);
        expect(c.profiles, hasLength(2));
        expect(
          c.providerAutoCandidates(c.subscriptions.single).single.sni,
          'name1.invalid',
        );
      }, createHttpClient: (_) => SubscriptionHttp(reply));
    },
  );

  for (final android in [true, false]) {
    test(
      'HTTPS delivers a complete subscription at its own signed URL (android=$android)',
      () async {
        final fixture = await SubscriptionTls.bind();
        addTearDown(() => fixture.server.close(force: true));
        final dir = await Directory.systemTemp.createTemp(
          'velum-provider-json-',
        );
        addTearDown(() => dir.delete(recursive: true));
        final parent = Zone.current;
        const path = '/signed?key=x%2By&a=1&a=2';
        final url = 'https://127.0.0.1:${fixture.server.port}$path';
        final requests = <String>[];
        final json = _all(large: true);
        expect(utf8.encode(json).length, greaterThan(maxImportBytes));
        var body = json;
        fixture.server.listen((req) async {
          requests.add(req.uri.toString());
          final bytes = utf8.encode(body);
          final zipped = requests.length.isEven;
          final response = req.response;
          // The very same signed link returns JSON, including when the server
          // does not supply a title or a JSON-specific content type.
          response.headers.contentType = ContentType.text;
          if (zipped) response.headers.set('content-encoding', 'gzip');
          response.add(zipped ? gzip.encode(bytes) : bytes);
          await response.close();
        });
        Future<Map<String, dynamic>> offline(
          String method,
          Map<String, dynamic>? _,
        ) async => {'state': 'disconnected'};
        VelumClient open() {
          final c = android
              ? VelumClient.android(directory: dir, request: offline)
              : VelumClient(directory: dir, daemonRequest: offline);
          addTearDown(c.dispose);
          return c;
        }

        void check(VelumClient c) {
          final s = c.subscriptions.single;
          expect(s.url, url);
          expect(s.fullXray, isFalse);
          expect(s.originalOnly, isFalse);
          expect(s.autoTitle, 'Quantum | Авто');
          expect(c.providerAutoCandidates(s), hasLength(185));
          expect(s.suggestedRouting!.rules.first['action'], 'direct');
          expect(s.approvedRouting, isNull);
          expect(c.profiles, hasLength(187));
          expect(c.profiles[185].sni, 'name185.invalid');
          expect(
            Uri.parse(c.profiles[185].uri).queryParameters['path'],
            '/edge/185',
          );
          expect(c.profiles[186].sni, 'name186.invalid');
        }

        await HttpOverrides.runZoned(
          () async {
            final c = open();
            await c.importText(url);
            check(c);
            await c.select(185);
            await c.toggleFavorite(185);
            final id = c.subscriptions.single.id;
            await c.configureSubscription(
              id,
              autoUpdate: true,
              intervalMinutes: 15,
            );
            body = base64.encode(utf8.encode(json));
            await c.checkSubscriptionUpdates(
              now: DateTime.now().add(const Duration(hours: 1)),
            );
            check(c);
            expect(
              c.subscriptions.single.importFormat,
              SubscriptionFormat.encodedXray,
            );
            final preview = await c.previewSubscription(c.subscriptions.single);
            expect(
              (
                preview.imported,
                preview.autoGroups,
                preview.withSni,
                preview.xhttp,
              ),
              (187, 1, 187, 93),
            );
            await preview.apply();
            // A provider can label the two final network rules separately.
            // Neither the group nor the proposed Geo/direct policy may vanish.
            final rows = jsonDecode(json) as List;
            final routing = rows.first['routing'];
            routing['domainStrategy'] = 'ASIS';
            final pool = routing['balancers'].single;
            pool['selector'] = 'member-';
            pool['strategy'] = {'type': 'leastping', 'settings': {}};
            final rules = routing['rules'] as List;
            rules.first['domain'] = 'domain:example.invalid';
            final end = rules.removeLast() as Map<String, dynamic>;
            rules.first['ruleTag'] = 'private-tag';
            for (final transport in ['UDP', 'tcp']) {
              rules.add({...end, 'ruleTag': transport, 'network': [transport]});
            }
            body = jsonEncode(rows);
            await c.updateSubscription(id);
            check(c);
            expect(c.profiles[c.selected].sni, 'name185.invalid');
            expect(c.profiles[c.selected].favorite, isTrue);
            rules.last['port'] = '443';
            body = jsonEncode(rows);
            await expectLater(c.updateSubscription(id), throwsFormatException);
            check(c);
            final resumed = open();
            // Startup of unrelated desktop services belongs to the desktop lab.
            final saved = await File('${dir.path}/profiles.json')
                .readAsString();
            expect(saved, isNot(contains('untrusted.invalid')));
            expect(saved, isNot(contains('ignored-')));
            expect(saved, isNot(contains('private-tag')));
            expect(saved, contains('Quantum | Авто'));
            if (android) {
              await resumed.initialize();
              check(resumed);
            }
            final client = android ? resumed : c;
            body = json.replaceFirst(
              '"security":"tls"',
              '"security":"unknown"',
            );
            await expectLater(
              client.updateSubscription(id),
              throwsFormatException,
            );
            check(client);
            expect(client.profiles[client.selected].sni, 'name185.invalid');
            expect(client.profiles[client.selected].favorite, isTrue);
            expect(requests, List.filled(6, path));
          },
          createHttpClient: (_) => parent.run(
            () =>
                HttpClient(context: fixture.trustedContext)
                  ..findProxy = (_) => 'DIRECT',
          ),
        );
      },
    );
  }

  test(
    'a valid but incomplete refresh cannot silently lose Auto at equal count',
    () async {
      final dir = await Directory.systemTemp.createTemp('velum-provider-auto-');
      addTearDown(() => dir.delete(recursive: true));
      final c = VelumClient.android(
        directory: dir,
        request: (_, _) => fail('Unexpected service call'),
      );
      addTearDown(c.dispose);
      final calls = <String>[];
      final complete = _all();
      final bare = jsonEncode((jsonDecode(complete) as List).skip(1).toList());
      var reply = complete;
      await HttpOverrides.runZoned(() async {
        await c.importText(subscriptionTestUrl);
        final id = c.subscriptions.single.id;
        await c.configureSubscription(
          id,
          autoUpdate: true,
          intervalMinutes: 15,
        );
        final stamp = c.subscriptions.single.lastUpdated!;
        reply = bare;
        await c.checkSubscriptionUpdates(
          now: stamp.add(const Duration(hours: 1)),
        );
        final retained = c.subscriptions.single;
        expect(retained.error, contains('Авто'));
        expect(retained.lastUpdated, stamp);
        expect(retained.autoTransports, hasLength(185));
        await expectLater(c.updateSubscription(id), throwsFormatException);
        await expectLater(
          c.importText(subscriptionTestUrl),
          throwsFormatException,
        );
        final review = await c.previewSubscription(c.subscriptions.single);
        expect(review.shrinks, isFalse);
        expect(review.removesAuto, isTrue);
        expect(c.subscriptions.single.autoTransports, hasLength(185));
        await review.apply();
        expect(c.subscriptions.single.autoTransports, isEmpty);
        expect(c.profiles, hasLength(187));
        expect(calls, List.filled(5, 'compact'));
      }, createHttpClient: (_) => ExpandedSubscriptionHttp(reply, '', calls));
    },
  );

  test('optional expansion may add a shared provider policy without adding endpoints', () async {
    final dir = await Directory.systemTemp.createTemp('velum-rule-discovery-');
    addTearDown(() => dir.delete(recursive: true));
    final c = VelumClient.android(
      directory: dir,
      request: (_, _) => fail('Unexpected service call'),
    );
    addTearDown(c.dispose);
    final full = jsonEncode([for (var i = 0; i < 4; i++) _profile(i)]);
    final links = parseSubscription(
      full,
      fullXray: true,
    ).profiles.map((p) => p.uri).join('\n');
    final reads = <String>[];
    var reply = full.replaceFirst('name0.invalid', 'changed.invalid');
    await HttpOverrides.runZoned(() async {
      await c.importText(subscriptionTestUrl);
      expect(c.profiles.first.sni, 'name0.invalid');
      expect(c.subscriptions.single.fullXray, isFalse);
      expect(c.subscriptions.single.suggestedRouting, isNull);
      reply = full;
      await c.updateSubscription(c.subscriptions.single.id);
    }, createHttpClient: (_) => ExpandedSubscriptionHttp(links, reply, reads));
    expect(reads, ['compact', 'full', 'compact', 'full']);
    final s = c.subscriptions.single;
    expect(s.fullXray, isTrue);
    expect(s.suggestedRouting!.rules.first['value'], 'example.invalid');
    expect(s.approvedRouting, isNull);
    expect(c.profiles, hasLength(4));
  });

  test(
    'ordinary paste stays strict and oversized non-Xray payloads stay rejected',
    () async {
      final body = _all();
      expect(() => parseSubscription(body), throwsFormatException);
      final feed = await parseFetchedSubscription(body, 'feed');
      expect(feed.parsed.autoTitle, 'Quantum | Авто');
      for (final other in [
        '{"servers":[],"padding":"${'x' * maxImportBytes}"}',
        'vless://${'x' * maxImportBytes}',
        base64.encode(utf8.encode('vless://${'x' * maxImportBytes}')),
      ]) {
        await expectLater(
          parseFetchedSubscription(other, 'feed'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'bounded',
              contains('1 МБ'),
            ),
          ),
        );
      }
    },
  );
}
