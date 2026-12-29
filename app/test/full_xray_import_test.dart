import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_parse.dart';

import 'fixtures/subscription_tls.dart';

Map<String, dynamic> _node(int id, {String tag = 'proxy', String? sni}) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'vnext': [
      {
        'address': 'edge${id % 8}.invalid',
        'port': 443,
        'users': [
          {
            'id': '00000000-0000-4000-8000-000000000001',
            'encryption': 'none',
            if (id.isEven) 'flow': 'xtls-rprx-vision',
          },
        ],
      },
    ],
  },
  'streamSettings': {
    'network': id.isEven ? 'tcp' : 'xhttp',
    'security': id.isEven ? 'reality' : 'tls',
    if (id.isEven)
      'realitySettings': {
        'serverName': sni ?? 's$id.invalid',
        'publicKey': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'fingerprint': 'chrome',
      }
    else ...{
      'tlsSettings': <String, dynamic>{'serverName': sni ?? 's$id.invalid'},
      'xhttpSettings': {'path': '/edge/$id', 'host': 'front.invalid'},
    },
  },
};

Map<String, dynamic> _server(int id, {String? title, bool large = false}) => {
  'remarks': title ?? (id < 4 ? 'Primary $id' : 'Secondary $id'),
  'inbounds': [
    {'listen': '127.0.0.1', 'port': 1080},
  ],
  'outbounds': [
    _node(id),
    {'tag': 'direct', 'protocol': 'freedom'},
    {'tag': 'block', 'protocol': 'blackhole'},
  ],
  'dns': {
    'servers': ['provider-dns.invalid'],
  },
  'routing': {
    'rules': [
      {
        'outboundTag': 'direct',
        'domain': [
          for (var i = 0; i < (large ? 240 : 1); i++)
            'domain:rule$i.example.invalid',
        ],
      },
    ],
  },
};

Map<String, dynamic> _auto(Iterable<Map<String, dynamic>> nodes) => {
  'remarks': 'Provider Auto',
  'outbounds': nodes.toList(),
  'routing': {
    'balancers': [
      {
        'selector': ['member'],
        'tag': 'load',
        'strategy': {'type': 'leastPing'},
      },
    ],
  },
  'observatory': {
    'probeURL': 'https://do-not-contact.invalid/private',
    'subjectSelector': ['member'],
  },
};

List<Map<String, dynamic>> _aggregate() => [
  _auto([for (var i = 0; i < 185; i++) _node(i, tag: 'member$i')]),
  for (var i = 0; i < 187; i++) _server(i, large: true),
];

void main() {
  test(
    'explicit Xray keeps every transport and never imports provider policy',
    () async {
      final body = jsonEncode(_aggregate());
      expect(utf8.encode(body).length, greaterThan(maxImportBytes));
      expect(() => parseSubscription(body), throwsFormatException);
      final result = await parseFetchedSubscription(
        body,
        'test',
        preview: true,
        fullXray: true,
      );
      final rows = result.parsed.profiles;
      expect(result.parsed.received, 187);
      expect(result.parsed.autoGroups, 1);
      expect(result.counts, (withSni: 187, tcp: 94, xhttp: 93));
      expect(rows.map((p) => p.id).toSet(), hasLength(187));
      expect(rows.take(4).map((p) => p.name), [
        'Primary 0',
        'Primary 1',
        'Primary 2',
        'Primary 3',
      ]);
      expect(rows.last.name, 'Secondary 186');
      for (final (i, p) in rows.indexed) {
        expect(p.sni, 's$i.invalid');
        expect(p.uri, isNot(contains('provider-dns')));
        expect(p.uri, isNot(contains('do-not-contact')));
        expect(p.uri, isNot(contains('direct')));
        if (i.isOdd) {
          expect(Uri.parse(p.uri).queryParameters['path'], '/edge/$i');
        }
      }
    },
  );

  test(
    'balancer order cannot erase aliases, a missing member or a different SNI',
    () {
      final members = _auto([
        _node(1, tag: 'member1'),
        _node(1, tag: 'member2', sni: 'other.invalid'),
        _node(2, tag: 'member3'),
      ]);
      final aliases = [_server(1, title: 'South'), _server(1, title: 'North')];
      for (final feed in [
        [members, ...aliases],
        [...aliases, members],
      ]) {
        final rows = parseSubscription(
          jsonEncode(feed),
          fullXray: true,
        ).profiles;
        expect(rows, hasLength(4));
        expect(rows.take(2).map((p) => p.name), ['South', 'North']);
        expect(rows.map((p) => p.sni), [
          's1.invalid',
          's1.invalid',
          'other.invalid',
          's2.invalid',
        ]);
      }
    },
  );

  test(
    'strict import stays strict and opt-in never downgrades an outbound',
    () {
      final basic = jsonEncode([_server(1)]);
      expect(() => parseSubscription(basic), throwsFormatException);
      expect(parseSubscription(basic, fullXray: true).profiles, hasLength(1));
      final insecure = _node(1);
      insecure['streamSettings']['tlsSettings']['allowInsecure'] = true;
      final pin = _node(1);
      pin['streamSettings']['tlsSettings']['pinnedPeerCertificateChainSha256'] =
          ['secret'];
      final chained = _node(1)..['proxySettings'] = {'tag': 'hidden'};
      for (final raw in [
        'trojan://fake@host.invalid:443',
        '{"remarks":"private","remarks":"shadowed"}',
        jsonEncode([
          _server(2),
          {
            ..._server(1),
            'outbounds': [insecure],
          },
        ]),
        jsonEncode([
          _server(2),
          {
            ..._server(1),
            'outbounds': [pin],
          },
        ]),
        jsonEncode([
          _server(2),
          {
            ..._server(1),
            'outbounds': [chained],
          },
        ]),
        jsonEncode([
          _server(2),
          {
            ..._server(1),
            'outbounds': [
              {'protocol': 'unknown'},
            ],
          },
        ]),
        jsonEncode([
          _auto([_node(1), _node(1)]),
        ]),
        jsonEncode([
          _server(2),
          {..._server(1), 'transport': {}},
        ]),
        jsonEncode([
          _server(2),
          {..._server(1), 'Outbounds': []},
        ]),
        jsonEncode(List.filled(501, _server(1))),
        '[' * 65 + ']' * 65,
        ' ' * (maxFullXrayBytes + 1),
      ]) {
        expect(
          () => parseSubscription(raw, fullXray: true),
          throwsFormatException,
        );
      }
    },
  );

  test('loopback HTTPS upgrades 4 to 187 only after approval and remembers the format', () async {
    final fixture = await SubscriptionTls.bind();
    addTearDown(() => fixture.server.close(force: true));
    final directory = await Directory.systemTemp.createTemp('velum-full-test-');
    addTearDown(() => directory.delete(recursive: true));
    final parent = Zone.current;
    final original =
        'https://127.0.0.1:${fixture.server.port}/feed?id=redacted&x=2&x=1';
    const normal = '/feed?id=redacted&x=2&x=1';
    const full = '$normal&format=xray';
    final requests = <String>[];
    final small = parseSubscription(
      jsonEncode([for (var i = 0; i < 4; i++) _server(i)]),
      fullXray: true,
    ).profiles.map((p) => p.uri).join('\n');
    var large = jsonEncode(_aggregate());
    fixture.server.listen((req) async {
      requests.add(req.uri.toString());
      req.response.headers.contentType = ContentType.json;
      req.response.write(req.uri.toString() == full ? large : small);
      await req.response.close();
    });

    VelumClient open() {
      final c = VelumClient.android(
        directory: directory,
        request: (_, _) async => {'state': 'disconnected'},
      );
      addTearDown(c.dispose);
      return c;
    }

    await HttpOverrides.runZoned(
      () async {
        final c = open();
        await c.importText(original);
        expect(c.profiles, hasLength(4));
        await c.select(1);
        await c.toggleFavorite(1);
        await c.rename(1, 'Chosen');
        final old = c.subscriptions.single;
        final preview = await c.previewSubscription(old, fullXray: true);
        expect(
          (preview.current, preview.imported, preview.autoGroups),
          (4, 187, 1),
        );
        expect(c.profiles, hasLength(4));
        expect(c.subscriptions.single.fullXray, isFalse);
        await preview.apply();
        expect(requests, [normal, full]);
        expect(c.profiles, hasLength(187));
        expect(c.subscriptions.single.url, original);
        expect(c.subscriptions.single.id, old.id);
        expect(c.subscriptions.single.fullXray, isTrue);
        expect(c.subscriptions.single.autoTitle, 'Provider Auto');
        final resumed = open();
        await resumed.initialize();
        expect(resumed.subscriptions.single.autoTitle, 'Provider Auto');
        expect(resumed.providerAutoCandidates(resumed.subscriptions.single), hasLength(185));
        expect(resumed.profiles, hasLength(187));
        expect(resumed.profiles[resumed.selected].name, 'Chosen');
        expect(resumed.profiles[resumed.selected].favorite, isTrue);
        final renamed = _aggregate();
        renamed.first['remarks'] = 'Quantum | Авто';
        large = jsonEncode(renamed);
        await resumed.updateSubscription(old.id);
        expect(resumed.subscriptions.single.autoTitle, 'Quantum | Авто');
        await resumed.importText(original);
        expect(requests, [normal, full, full, full]);
        await resumed.configureSubscription(
          old.id,
          autoUpdate: true,
          intervalMinutes: 15,
        );
        final last = resumed.subscriptions.single.lastUpdated!;
        await resumed.checkSubscriptionUpdates(
          now: last.add(const Duration(hours: 1)),
        );
        expect(requests.last, full);
        expect(requests, hasLength(5));
        final before = resumed.profiles.map((p) => p.uri).toList();
        large = small;
        await expectLater(
          resumed.updateSubscription(old.id),
          throwsFormatException,
        );
        large = jsonEncode([_server(0)]);
        await expectLater(
          resumed.updateSubscription(old.id),
          throwsFormatException,
        );
        expect(resumed.profiles.map((p) => p.uri), before);
        expect(resumed.subscriptions.single.fullXray, isTrue);
        expect(resumed.subscriptions.single.autoTitle, 'Quantum | Авто');
        final revert = await resumed.previewSubscription(
          resumed.subscriptions.single,
          fullXray: false,
        );
        expect(revert.shrinks, isTrue);
        revert.discard();
        expect(requests.last, normal);
        expect(resumed.subscriptions.single.fullXray, isTrue);
      },
      createHttpClient: (_) => parent.run(
        () => HttpClient(context: fixture.trustedContext)
          ..findProxy = (_) => 'DIRECT',
      ),
    );
  });
}
