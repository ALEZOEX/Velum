import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

void main() {
  test('replacement retains the reason discovery skipped a query', () async {
    const next = 'https://other.invalid/new?key=synthetic';
    const row = 'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443';
    final compact = base64.encode(utf8.encode('$row?type=tcp#Node'));
    final directory = await Directory.systemTemp.createTemp('velum-replace-');
    addTearDown(() => directory.delete(recursive: true));
    final forgotten = <String>[];
    final client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        expect(method, 'forgetSource');
        forgotten.add(body!['source'] as String);
        return {'forgotten': true};
      },
    )..state = 'disconnected';
    addTearDown(client.dispose);
    final calls = <String>[];
    var url = subscriptionTestUrl;
    await HttpOverrides.runZoned(
      () async {
        await client.importText(url, fullXray: false);
        final before = client.subscriptions.single;
        url = next;
        final review = await client.previewSubscriptionReplacement(
          before,
          next,
        );
        expect(client.subscriptions.single, same(before));
        expect(client.discoveryMessage(before), isNull);
        expect(forgotten, isEmpty);
        await review.apply();
        expect(forgotten.single, matches(RegExp(r'^[0-9a-f]{16}$')));
        expect(calls, ['compact', 'compact']);
        final saved = client.subscriptions.single;
        expect(saved.url, next);
        expect(
          client.discoveryMessage(saved),
          contains('не меняет такую ссылку автоматически'),
        );
        expect(client.discoveryMessage(saved), isNot(contains('synthetic')));
        expect(client.discoveryMessage(before), isNull);
        url = 'https://other.invalid/different';
        await client.previewSubscriptionReplacement(saved, url);
        expect(calls, ['compact', 'compact', 'compact', 'full']);
        expect(forgotten, hasLength(1));
        expect(client.subscriptions.single, same(saved));
        expect(
          client.discoveryMessage(saved),
          contains('не меняет такую ссылку автоматически'),
        );
      },
      createHttpClient: (_) =>
          ExpandedSubscriptionHttp(compact, '', calls, url: url),
    );
  });
}
