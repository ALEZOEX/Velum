import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _count = 204;
const _members = 202;

// Two synthetic gRPC nodes sit outside the compact TCP/XHTTP subset. The last
// four entries mix the two common transports across the Auto boundary.
String _transport(int i) => switch (i) {
  < 2 => 'grpc',
  < 7 || 200 || 202 => 'tcp',
  _ => 'xhttp',
};

Map<String, Object> _record(int? node) => {
  'remarks': node == null ? 'Test | Auto' : 'Node $node',
  'outbounds': [
    for (final i in node == null ? List.generate(_members, (i) => i) : [node])
      {
        'tag': node == null ? 'member-$i' : 'proxy',
        'protocol': 'vless',
        'settings': {'address': 'edge.invalid', 'port': 443, 'id': _id},
        'streamSettings': {
          'network': _transport(i),
          if (_transport(i) == 'xhttp') 'xhttpSettings': {'path': '/edge'},
          if (_transport(i) == 'grpc')
            'grpcSettings': {
              'serviceName': 'stream',
              'authority': 'name$i.invalid',
              'multiMode': false,
            },
          'security': 'tls',
          'tlsSettings': {'serverName': 'name$i.invalid'},
        },
      },
    {'tag': 'direct', 'protocol': 'freedom'},
  ],
  'routing': {
    if (node == null)
      'balancers': [
        {
          'tag': 'pool',
          'selector': ['member-'],
          'strategy': {'type': 'leastPing'},
        },
      ],
    'rules': [
      for (var i = 0; i < 111; i++)
        {
          'type': 'field',
          'outboundTag': 'direct',
          'domain': ['domain:site$i.invalid'],
        },
      {
        'type': 'field',
        if (node == null) 'balancerTag': 'pool' else 'outboundTag': 'proxy',
        'network': 'tcp,udp',
      },
    ],
  },
};

void main() {
  test('compact fallback preserves expanded pool and pending policy after restart', () async {
    final directory = await Directory.systemTemp.createTemp('velum-expanded-');
    addTearDown(() => directory.delete(recursive: true));
    final compact = base64.encode(
      utf8.encode(
        [
          for (var i = _count - 4; i < _count; i++)
            'vless://$_id@edge.invalid:443?security=tls&type=${_transport(i)}&sni=name$i.invalid'
                '${_transport(i) == 'xhttp' ? '&path=%2Fedge' : ''}#Node%20$i',
        ].join('\n'),
      ),
    );
    final expanded = jsonEncode([
      _record(null),
      ...List.generate(_count, _record),
    ]);
    var full = '';
    final calls = <String>[];
    late String expandedId;

    void check(VelumClient client) {
      final source = client.subscriptions.single;
      expect(client.profiles[client.selected].id, expandedId);
      expect(source.title, 'Primary');
      expect(source.fullXray, isTrue);
      expect(
        client.profiles.map((p) => Uri.parse(p.uri).queryParameters['type']),
        List.generate(_count, _transport),
      );
      expect(source.autoTitle, 'Test | Auto');
      expect(
        client.providerAutoCandidates(source).map((p) => p.sni),
        unorderedEquals(List.generate(_members, (i) => 'name$i.invalid')),
      );
      expect(
        client.profiles.map((p) => p.sni),
        List.generate(_count, (i) => 'name$i.invalid'),
      );
      expect(client.profiles[client.selected].sni, 'name202.invalid');
      expect(client.profiles[client.selected].favorite, isTrue);
      expect(source.approvedRouting, isNull);
      expect(
        source.suggestedRouting!.rules.where((r) => r['action'] == 'direct'),
        hasLength(111),
      );
    }

    await HttpOverrides.runZoned(() async {
      for (final restart in [false, true]) {
        final client = VelumClient.android(
          directory: directory,
          request: (_, _) async => {'state': 'disconnected'},
        );
        try {
          await client.initialize();
          if (!restart) {
            await client.importText(subscriptionTestUrl);
            expect(client.profiles, hasLength(4));
            await client.select(2);
            await client.toggleFavorite(2);
            full = expanded;
            await client.updateSubscription(client.subscriptions.single.id);
            expandedId = client.profiles[client.selected].id;
          } else {
            check(client);
            full = compact;
            await expectLater(
              client.updateSubscription(client.subscriptions.single.id),
              throwsFormatException,
            );
          }
          check(client);
        } finally {
          await client.shutdown();
          client.dispose();
        }
      }
    }, createHttpClient: (_) => ExpandedSubscriptionHttp(compact, full, calls));
    expect(calls, ['compact', 'full', 'compact', 'full', 'full']);
  });
}
