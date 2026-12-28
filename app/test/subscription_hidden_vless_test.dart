import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _base = 'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443';
const _first = '$_base?security=tls&sni=front.invalid#Node';
const _second = '$_base?sni=front.invalid&security=tls#Node';
const _extra = '$_base?security=tls&sni=other.invalid#Other';

void main() {
  late VelumClient client;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('velum-hide-');
    addTearDown(() => directory.delete(recursive: true));
    client = VelumClient.android(
      directory: directory,
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
  });

  test('hiding one VLESS row keeps its reordered favourite on growth', () async {
    var body = '$_first\n$_second';
    await HttpOverrides.runZoned(() async {
      await client.importText(subscriptionTestUrl);
      expect(client.profiles.map((p) => p.uri), [_first, _second]);
      await client.toggleFavorite(1);
      await client.hideSubscriptionProfile(client.profiles.first);
      expect(client.profiles.single.uri, _second);
      expect(client.profiles.single.favorite, isTrue);

      // Growth masks the accidental second exclusion from the shrink check.
      body += '\n$_extra';
      final id = client.subscriptions.single.id;
      await client.updateSubscription(id);
      expect(client.profiles.map((p) => p.uri), [_second, _extra]);
      expect(client.profiles.first.favorite, isTrue);
      await client.resetHiddenServers(client.subscriptions.single);
      await client.updateSubscription(id);
      expect(client.profiles.map((p) => p.uri), [_first, _second, _extra]);
      expect(client.profiles.singleWhere((p) => p.favorite).uri, _second);
    }, createHttpClient: (_) => SubscriptionHttp(body));
  });

  test('other providers do not break hiding after a query reorder', () async {
    var url = subscriptionTestUrl;
    var body = '$_first\n$_extra';
    await HttpOverrides.runZoned(
      () async {
        await client.importText(url);
        final id = client.subscriptions.single.id;
        url = 'https://other.invalid/list';
        body = _second;
        await client.importText(url);
        await client.hideSubscriptionProfile(client.profiles.first);
        url = subscriptionTestUrl;
        body = '$_second\n$_extra';
        await client.updateSubscription(id);
        expect(client.profiles.map((p) => p.uri), [_extra, _second]);
        expect(client.profiles.last.subscriptionId, isNot(id));
        await client.resetHiddenServers(client.subscriptions.first);
        await client.updateSubscription(id);
        expect(client.profiles.map((p) => p.uri), [_second, _extra, _second]);
      },
      createHttpClient: (_) => ExpandedSubscriptionHttp(body, '', [], url: url),
    );
  });
}
