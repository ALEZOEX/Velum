import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/models.dart';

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

void main() {
  for (final android in [true, false]) {
    test(
      'implicit TCP refresh preserves selection and discovers Auto (android=$android)',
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
              ExpandedSubscriptionHttp(_compact, _full, calls, title: named),
        );
        expect(calls, ['compact', 'compact', 'full']);
        final source = client.subscriptions.single;
        expect(source.fullXray, isTrue);
        expect(client.profiles, hasLength(181));
        final selected = client.profiles[client.selected];
        expect(selected.name, 'Home');
        expect(selected.sni, 'front-2.invalid');
        expect(client.profiles.where((p) => p.favorite).single, same(selected));
        expect(
          client.providerAutoCandidates(source).map((p) => p.sni),
          unorderedEquals(List.generate(181, (i) => 'front-$i.invalid')),
        );
        expect(source.suggestedRouting?.rules.first['action'], 'direct');
        expect(source.approvedRouting, isNull);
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
