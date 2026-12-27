import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

String _rows(Iterable<int> indices, String address) => jsonEncode([
  for (final i in indices)
    {
      'remarks': 'North',
      'protocol': 'vless',
      'settings': {
        'address': address,
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
      },
      'streamSettings': {
        'network': 'tcp',
        'security': 'tls',
        'tlsSettings': {'serverName': 'front-$i.invalid'},
      },
    },
]);

void main() {
  for (final rotate in [false, true]) {
    test(
      'same-name Xray rows track preferences by SNI and live VPN by URI (rotate=$rotate)',
      () async {
        final directory = await Directory.systemTemp.createTemp('velum-sni-');
        addTearDown(() => directory.delete(recursive: true));
        final client = VelumClient.android(
          directory: directory,
          request: (_, _) => fail('Refreshing a feed must not switch the VPN'),
        );
        addTearDown(() async {
          await client.shutdown();
          client.dispose();
        });
        const first = '192.0.2.1';
        final next = rotate ? '192.0.2.2' : first;
        var body = _rows([0, 1], first);
        await HttpOverrides.runZoned(() async {
          await client.importText(subscriptionTestUrl);
          final id = client.subscriptions.single.id;
          await client.select(1);
          await client.rename(1, 'Personal');
          await client.toggleFavorite(0);
          final original = client.profiles[1];
          client.state = 'running';
          client.status['activeProfile'] = original.fingerprint;

          void check(int count) {
            expect(client.profiles, hasLength(count));
            final selected = client.profiles[client.selected];
            expect(selected.sni, 'front-1.invalid');
            expect(selected.name, 'Personal');
            expect(selected.server, next);
            expect(selected.id, rotate ? isNot(original.id) : original.id);
            expect(client.running, isTrue);
            expect(client.activeProfile, original.fingerprint);
            expect(client.activeProfileMismatch, rotate);
            expect(
              client.profiles.where((p) => p.favorite).single.sni,
              'front-0.invalid',
            );
          }

          final all = List.generate(188, (i) => i);
          body = _rows(all.reversed, next);
          await client.updateSubscription(id);
          check(188);
          body = _rows(all, next);
          await client.updateSubscription(id);
          check(188);
          body = _rows([1, 0], next);
          final review = await client.previewSubscription(
            client.subscriptions.single,
          );
          expect(review.shrinks, isTrue);
          await review.apply();
          check(2);

          // Even the original IP and label cannot identify a different SNI.
          body = _rows([2, 0], first);
          await client.updateSubscription(id);
          expect(
            client.profiles.map((p) => p.sni),
            isNot(contains(original.sni)),
          );
          expect(client.running, isTrue);
          expect(client.activeProfile, original.fingerprint);
          expect(client.activeProfileMismatch, isTrue);
        }, createHttpClient: (_) => SubscriptionHttp(body));
      },
    );
  }
}
