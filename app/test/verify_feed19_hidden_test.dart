import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

void main() {
  test('hiding one VLESS row keeps its reordered favourite on growth', () async {
    const base = 'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443';
    const first = '$base?security=tls&sni=front.invalid#Node';
    const second = '$base?sni=front.invalid&security=tls#Node';
    const extra = '$base?security=tls&sni=other.invalid#Other';
    final directory = await Directory.systemTemp.createTemp('velum-hide-');
    addTearDown(() => directory.delete(recursive: true));
    final client = VelumClient.android(
      directory: directory,
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    var body = '$first\n$second';
    await HttpOverrides.runZoned(() async {
      await client.importText(subscriptionTestUrl);
      expect(client.profiles.map((p) => p.uri), [first, second]);
      await client.toggleFavorite(1);
      await client.hideSubscriptionProfile(client.profiles.first);
      expect(client.profiles.single.uri, second);
      expect(client.profiles.single.favorite, isTrue);

      // Growth masks the accidental second exclusion from the shrink check.
      body += '\n$extra';
      await client.updateSubscription(client.subscriptions.single.id);
      expect(client.profiles.map((p) => p.uri), [second, extra]);
      expect(client.profiles.first.favorite, isTrue);
    }, createHttpClient: (_) => SubscriptionHttp(body));
  });
}
