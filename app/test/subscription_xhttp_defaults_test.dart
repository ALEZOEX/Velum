import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_discovery.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _defaults = '&mode=auto&path=%2F&host=';

String _link(int i, String options) =>
    'vless://$_id@edge.invalid:443?type=xhttp&security=tls'
    '&sni=front-$i.invalid$options#Node-$i';

String _compact(String first) => base64.encode(
  utf8.encode(
    [
      _link(0, first),
      _link(1, '&mode=auto'),
      _link(2, _defaults),
      _link(3, '&mode=&path='),
    ].join('\n'),
  ),
);

final _full = jsonEncode({
  'outbounds': [
    for (var i = 187; i >= 0; i--)
      {
        'tag': 'Node-$i',
        'protocol': 'vless',
        'settings': {'address': 'edge.invalid', 'port': 443, 'id': _id},
        'streamSettings': {
          'network': 'xhttp',
          'security': 'tls',
          'tlsSettings': {'serverName': 'front-$i.invalid'},
          if (i == 3) 'xhttpSettings': {'mode': 'auto', 'path': '/'},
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

class _Feed extends ExpandedSubscriptionHttp {
  _Feed(List<String> calls, this.manual, bool named)
    : super(_compact(_defaults), _full, calls, title: named);

  final bool manual;

  @override
  Future<HttpClientRequest> getUrl(Uri target) {
    if (manual && target.query != 'format=xray') {
      expect(target.toString(), '$subscriptionTestUrl?format=links');
      return super.getUrl(Uri.parse(subscriptionTestUrl));
    }
    return super.getUrl(target);
  }
}

void main() {
  test('only one unambiguous SNI alias and empty flow match Xray', () {
    final full = parseSubscription(_full, fullXray: true);
    final original = utf8.decode(base64.decode(_compact('')));
    bool accepted(String sni) {
      final rows = original.replaceFirst('sni=front-0.invalid', sni);
      return isExpandedFeed(parseSubscription(rows), full);
    }

    for (final key in ['serverName', 'server_name', 'sNi', 'peer', 's%6ei']) {
      expect(accepted('$key=front-0.invalid'), isTrue, reason: key);
    }
    expect(accepted('sni=front-0.invalid&flow='), isTrue);
    for (final other in [
      'serverName=other.invalid',
      'server_name=',
      'peer=front-0.invalid&sni=other.invalid',
      'sni=front-0.invalid&serverName=front-0.invalid',
      'sni=front-0.invalid&peer=ignored.invalid',
      'peer=front-0.invalid&peer=front-0.invalid',
      'serverName=front-0.invalid&flow=xtls-rprx-vision',
      'sni=front-0.invalid&flow=&flow=',
      'sni=front-0.invalid&Flow=',
      'SN%C4%B0=front-0.invalid',
    ]) {
      expect(accepted(other), isFalse, reason: other);
    }
    final link = _link(0, '');
    final alias = link.replaceFirst('sni=', 'serverName=');
    expect(
      parseProfile(alias).providerDigest,
      isNot(parseProfile(link).providerDigest),
    );
    expect(parseProfile(alias).uri, alias);
  });

  test('XHTTP defaults preserve every label and all non-default fields', () {
    final full = parseSubscription(_full, fullXray: true);
    bool expands(String first) =>
        isExpandedFeed(parseSubscription(_compact(first)), full);
    expect(expands(''), isTrue);
    for (final option in [
      '&mode=stream-up',
      '&path=%2Fedge',
      '&host=cdn.invalid',
      '&mode=auto&mode=auto',
      '&path=/&path=/',
      '&host=&host=',
    ]) {
      expect(expands(option), isFalse, reason: option);
    }
    final plain = _link(0, '');
    final explicit = _link(0, _defaults);
    expect(
      parseProfile(plain).providerDigest,
      isNot(parseProfile(explicit).providerDigest),
    );
    String? key(String raw) =>
        vlessSubscriptionIdentity(raw, compareXrayDefaults: true)?.$1;
    expect(
      key(plain.replaceFirst('xhttp', 'tcp')),
      isNot(key(explicit.replaceFirst('xhttp', 'tcp'))),
    );
  });

  for (final android in [true, false]) {
    for (final manual in [true, false]) {
      test(
        'XHTTP defaults on upgrade and refresh (android=$android manual=$manual)',
        () async {
          final directory = await Directory.systemTemp.createTemp(
            'velum-xhttp-',
          );
          addTearDown(() => directory.delete(recursive: true));
          final client = android
              ? VelumClient.android(
                  directory: directory,
                  request: (_, _) => fail('Unexpected platform call'),
                )
              : VelumClient(
                  directory: directory,
                  daemonRequest: (_, _) => fail('Unexpected daemon call'),
                );
          addTearDown(client.dispose);
          final calls = <String>[];
          final url = manual
              ? '$subscriptionTestUrl?format=links'
              : subscriptionTestUrl;
          var named = manual;
          await HttpOverrides.runZoned(() async {
            await client.importText(url);
            expect(calls, ['compact']);
            expect(client.profiles, hasLength(4));
            await client.select(2);
            await client.toggleFavorite(2);
            final source = client.subscriptions.single;
            if (manual) {
              expect(source.title, 'Primary');
              final review = await client.previewSubscription(
                source,
                fullXray: true,
              );
              expect(
                (review.current, review.imported, review.withSni, review.xhttp),
                (4, 188, 188, 188),
              );
              expect(client.profiles, hasLength(4));
              await review.apply();
            } else {
              named = true;
              await client.updateSubscription(source.id);
            }
            expect(client.subscriptions.single.fullXray, isTrue);
            await client.updateSubscription(source.id);
          }, createHttpClient: (_) => _Feed(calls, manual, named));
          expect(calls, ['compact', if (!manual) 'compact', 'full', 'full']);
          final saved = client.subscriptions.single;
          expect(saved.url, url);
          expect(client.profiles, hasLength(188));
          final selected = client.profiles[client.selected];
          expect(selected.sni, 'front-2.invalid');
          expect(
            client.profiles.where((p) => p.favorite).single,
            same(selected),
          );
          expect(client.providerAutoCandidates(saved), hasLength(188));
          expect(saved.suggestedRouting?.rules.first['action'], 'direct');
          expect(saved.approvedRouting, isNull);
        },
      );
    }
  }
}
