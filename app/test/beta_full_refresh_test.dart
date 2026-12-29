import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _id = '00000000-0000-4000-8000-000000000001';

Map<String, dynamic> _node(int i, String tag) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {'address': 'edge.invalid', 'port': 443, 'id': _id},
  'streamSettings': {
    'security': 'tls',
    'tlsSettings': {'serverName': 'front-$i.invalid'},
  },
};

String _feed(int count, {bool reverse = false, bool conflict = false}) {
  final indices = List.generate(count, (i) => i);
  Map<String, dynamic> row(int? index) => {
    'remarks': index == null ? 'Auto' : 'Node-$index',
    'outbounds': [
      if (index == null)
        for (final i in indices) _node(i, i.isEven ? 'own-$i' : 'partner-$i')
      else
        _node(index, 'proxy'),
      {'tag': 'direct', 'protocol': 'freedom'},
    ],
    'routing': {
      if (index == null)
        'balancers': [
          {
            'tag': 'best',
            'selector': ['own-', 'partner-'],
            'strategy': {'type': 'leastPing'},
          },
        ],
      'rules': [
        {
          'type': 'field',
          'domain': [
            conflict && index == 0
                ? 'domain:other.invalid'
                : 'domain:local.invalid',
          ],
          'outboundTag': 'direct',
        },
        {
          'type': 'field',
          'network': 'tcp,udp',
          if (index == null) 'balancerTag': 'best' else 'outboundTag': 'proxy',
        },
      ],
    },
  };
  final rows = [row(null), ...indices.map(row)];
  return jsonEncode(reverse ? rows.reversed.toList() : rows);
}

void main() {
  test('short conflicting reply preserves the reordered full feed and Auto', () async {
    final dir = await Directory.systemTemp.createTemp('velum-full-refresh-');
    addTearDown(() => dir.delete(recursive: true));
    final client = VelumClient.android(
      directory: dir,
      request: (_, _) => fail('Unexpected platform call'),
    );
    addTearDown(client.dispose);
    final compact = base64.encode(
      utf8.encode(
        [
          for (var i = 0; i < 4; i++)
            'vless://$_id@edge.invalid:443?security=tls&sni=front-$i.invalid#Node-$i',
        ].join('\n'),
      ),
    );
    final calls = <String>[];
    var body = _feed(182);
    var titled = false;
    await HttpOverrides.runZoned(
      () async {
        await client.importText(subscriptionTestUrl);
        expect(client.profiles, hasLength(4));
        final id = client.subscriptions.single.id;
        titled = true;
        await client.updateSubscription(id);
        expect(client.profiles, hasLength(182));
        final index = client.profiles.indexWhere(
          (p) => p.sni == 'front-179.invalid',
        );
        await client.select(index);
        await client.toggleFavorite(index);
        body = _feed(182, reverse: true);
        await client.updateSubscription(id);
        final saved = client.profiles.map((p) => (p.id, p.sni)).toList();
        expect(saved, hasLength(182));
        body = _feed(4, conflict: true);
        await expectLater(
          client.updateSubscription(id),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains('4 вместо 182'),
            ),
          ),
        );
        final source = client.subscriptions.single;
        expect(calls, ['compact', 'compact', 'full', 'full', 'full']);
        expect(source.declinedReply?.imported, 4);
        expect(source.fullXray, isTrue);
        expect(source.suggestedRouting?.rules.first['value'], 'local.invalid');
        expect(client.profiles.map((p) => (p.id, p.sni)), orderedEquals(saved));
        final selected = client.profiles[client.selected];
        expect(selected.sni, 'front-179.invalid');
        expect(selected.favorite, isTrue);
        expect(
          client.providerAutoCandidates(source).map((p) => p.sni),
          unorderedEquals(List.generate(182, (i) => 'front-$i.invalid')),
        );
      },
      createHttpClient: (_) =>
          ExpandedSubscriptionHttp(compact, body, calls, title: titled),
    );
  });
}
