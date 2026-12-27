import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';

String _link(int i) =>
    'vless://$_uuid@edge.invalid:443?sni=front-$i.invalid'
    '&security=tls&type=tcp&encryption=none#Node-$i';

Map<String, dynamic> _node(int i, String tag) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {'address': 'edge.invalid', 'port': 443, 'id': _uuid},
  'streamSettings': {
    'security': 'tls',
    'tlsSettings': {'serverName': 'front-$i.invalid'},
  },
};

void main() {
  test('link refresh requires unchanged SNI and unambiguous aliases', () async {
    final path = await Directory.systemTemp.createTemp('velum-alias-');
    addTearDown(() => path.delete(recursive: true));
    final client = VelumClient.android(
      directory: path,
      request: (_, _) => fail('Unexpected platform call'),
    );
    addTearDown(client.dispose);
    var body = [0, 1, 2].map(_link).join('\n');
    await HttpOverrides.runZoned(() async {
      await client.importText(subscriptionTestUrl);
      await client.toggleFavorite(1);
      await client.rename(2, 'Home');
      final next = _link(1)
          .replaceFirst('security=tls&type=tcp', 'type=tcp&security=tls');
      body = [
        _link(0),
        next,
        '${next}Alias',
        _link(2).replaceFirst('front-2', 'other'),
      ].join('\n');
      await client.updateSubscription(client.subscriptions.single.id);
      expect(client.profiles, hasLength(4));
      expect(client.profiles.any((p) => p.favorite || p.customName), isFalse);
    }, createHttpClient: (_) => SubscriptionHttp(body));
  });

  test('reviewed Xray to links shrink keeps the surviving favourite', () async {
    final path = await Directory.systemTemp.createTemp('velum-roundtrip-');
    addTearDown(() => path.delete(recursive: true));
    final client = VelumClient.android(
      directory: path,
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    final compact = [0, 1, 2, 3, 1, 2].map(_link).join('\n');
    var full = '';
    var url = subscriptionTestUrl;
    Subscription source() => client.subscriptions.single;
    Future<void> refresh() => client.updateSubscription(source().id);
    void checkChoice() {
      final chosen = client.profiles[client.selected];
      expect(chosen.sni, 'front-2.invalid');
      expect(chosen.name, 'Home');
      expect(client.profiles.where((p) => p.favorite).single, same(chosen));
    }

    await HttpOverrides.runZoned(
      () async {
        await client.importText(url);
        expect(client.profiles, hasLength(4));
        await client.select(2);
        await client.toggleFavorite(2);
        await client.rename(2, 'Home');
        full = jsonEncode([
          {
            'routing': {
              'balancers': [
                {
                  'tag': 'load',
                  'strategy': {'type': 'leastPing'},
                  'selector': ['auto-'],
                },
              ],
            },
            'outbounds': [for (var i = 0; i < 4; i++) _node(i, 'auto-$i')],
          },
          for (var i = 192; i >= 0; i--) _node(i, 'Node-$i'),
        ]);
        final growth = await client.previewSubscription(
          source(),
          fullXray: true,
        );
        await growth.apply();
        expect(client.profiles, hasLength(193));
        checkChoice();
        await client.hideSubscriptionProfile(client.profiles.last);
        await refresh();
        expect(client.providerAutoCandidates(source()), hasLength(3));
        checkChoice();

        full = jsonEncode([for (var i = 0; i < 4; i++) _node(i, 'Node-$i')]);
        url = 'https://other.invalid/list';
        final replacement = await client.previewSubscriptionReplacement(
          source(),
          url,
        );
        replacement.discard();
        url = subscriptionTestUrl;
        await expectLater(refresh(), throwsFormatException);
        expect(client.profiles, hasLength(192));
        checkChoice();

        final review = await client.previewSubscription(
          source(),
          fullXray: false,
        );
        expect((review.shrinks, review.imported, review.hidden), (true, 3, 1));
        await review.apply();
        expect(client.providerAutoCandidates(source()), isEmpty);
        checkChoice();
        await refresh();
        expect(client.profiles.map((p) => p.uri), [1, 2, 3].map(_link));
        checkChoice();
      },
      createHttpClient: (_) =>
          ExpandedSubscriptionHttp(compact, full, [], url: url),
    );
  });
}
