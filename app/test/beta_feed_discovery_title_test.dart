import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

class _Feed extends ExpandedSubscriptionHttp {
  _Feed(super.original, super.expanded, super.calls, this.header);

  final String header;

  @override
  Map<String, String> get responseHeaders => {'profile-title': header};
}

void main() {
  test(
    'only a usable title permits discovery from four links to 194 rows',
    () async {
      const id = '00000000-0000-4000-8000-000000000001';
      final links = [
        for (var i = 0; i < 4; i++)
          'vless://$id@edge.invalid:443?sni=front-$i.invalid'
              '&security=tls&type=tcp&encryption=none#Node-$i',
      ];
      final compact = base64.encode(utf8.encode(links.join('\n')));
      final full = jsonEncode([
        for (var i = 193; i >= 0; i--)
          {
            'remarks': 'Node-$i',
            'protocol': 'vless',
            'settings': {'address': 'edge.invalid', 'port': 443, 'id': id},
            'streamSettings': {
              'security': 'tls',
              'tlsSettings': {'serverName': 'front-$i.invalid'},
            },
          },
      ]);
      final path = await Directory.systemTemp.createTemp('velum-feed-title-');
      addTearDown(() => path.delete(recursive: true));
      final client = VelumClient.android(
        directory: path,
        request: (_, _) => fail('Unexpected platform call'),
      );
      addTearDown(client.dispose);
      final calls = <String>[];
      var header = 'base64:';
      await HttpOverrides.runZoned(() async {
        await client.importText(subscriptionTestUrl);
        expect(calls, ['compact']);
        expect(client.profiles, hasLength(4));
        await client.select(2);
        await client.toggleFavorite(2);
        final source = client.subscriptions.single;
        for (header in [
          'base64:!!!',
          'base64:/w==',
          '%20',
          'a%0Ab',
          'a' * 201,
        ]) {
          calls.clear();
          await client.updateSubscription(source.id);
          expect(calls, ['compact']);
          expect(
            client.discoveryMessage(client.subscriptions.single),
            contains('названия'),
          );
        }
        calls.clear();
        header = 'base64:${base64.encode(utf8.encode('Список'))}';
        await client.updateSubscription(source.id);
        expect(calls, ['compact', 'full']);
        expect(client.subscriptions.single.fullXray, isTrue);
        expect(client.profiles.map((p) => p.id).toSet(), hasLength(194));
        final selected = client.profiles[client.selected];
        expect(selected.sni, 'front-2.invalid');
        expect(client.profiles.where((p) => p.favorite).single, same(selected));
      }, createHttpClient: (_) => _Feed(compact, full, calls, header));
    },
  );
}
