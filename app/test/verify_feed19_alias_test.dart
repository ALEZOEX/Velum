import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

void main() {
  test('escaped SNI does not make an ambiguous alias unique', () async {
    const uuid = '00000000-0000-4000-8000-000000000001';
    const first = 'vless://$uuid@edge.invalid:443?sni=front.invalid'
        '&security=tls&type=tcp&encryption=none#First';
    final alias = first
        .replaceFirst('front.invalid', 'front%2Einvalid')
        .replaceFirst('#First', '#Second');
    final full = jsonEncode([
      {
        'remarks': 'Third',
        'protocol': 'vless',
        'settings': {'address': 'edge.invalid', 'port': 443, 'id': uuid},
        'streamSettings': {
          'security': 'tls',
          'tlsSettings': {'serverName': 'front.invalid'},
        },
      },
    ]);
    final path = await Directory.systemTemp.createTemp('velum-alias-');
    addTearDown(() => path.delete(recursive: true));
    final client = VelumClient.android(
      directory: path,
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    final calls = <String>[];
    await HttpOverrides.runZoned(
      () async {
        await client.importText(subscriptionTestUrl);
        expect(client.profiles, hasLength(2));
        await client.toggleFavorite(0);
        await client.rename(0, 'Home');
        final review = await client.previewSubscription(
          client.subscriptions.single,
          fullXray: true,
        );
        await review.apply();
        expect(calls, ['compact', 'full']);
        final saved = client.profiles.single;
        expect(saved.favorite, isFalse);
        expect(saved.customName, isFalse);
        expect(saved.name, 'Third');
      },
      createHttpClient: (_) =>
          ExpandedSubscriptionHttp('$first\n$alias', full, calls),
    );
  });
}
