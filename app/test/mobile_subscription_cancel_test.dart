import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

const _source = Subscription(
  id: 'existing',
  title: 'Source',
  url: 'https://old.invalid/feed',
);
const _first = 'https://first.invalid/feed';
const _second = 'https://second.invalid/feed';
const _link =
    'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443?security=tls&sni=edge.invalid#Node';

class _DelayedFeed extends SubscriptionHttp {
  _DelayedFeed(this.calls, this.gate)
    : super(base64.encode(utf8.encode(_link)));

  final List<String> calls;
  final Map<String, Completer<void>> gate;

  @override
  Map<String, String> get responseHeaders => {'profile-title': 'Feed'};

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    calls.add(url.toString());
    await gate[url.toString()]?.future;
    // Simulate an already buffered response even after the socket is closed.
    return super.getUrl(Uri.parse(subscriptionTestUrl));
  }
}

void main() {
  test(
    'cancelled preview cannot discover Xray or release its successor',
    () async {
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      )..state = 'disconnected';
      client.subscriptions.add(_source);
      addTearDown(client.dispose);
      final calls = <String>[];
      final gates = {_first: Completer<void>(), _second: Completer<void>()};

      await HttpOverrides.runZoned(() async {
        final token = SubscriptionCheck();
        final first = client.previewSubscriptionReplacement(
          _source,
          _first,
          check: token,
        );
        expect(calls, [_first]);
        token.cancel();
        final second = client.previewSubscriptionReplacement(_source, _second);
        expect(calls, [_first, _second]);

        gates[_first]!.complete();
        await expectLater(first, throwsFormatException);
        await expectLater(
          client.previewSubscriptionReplacement(_source, _first),
          throwsFormatException,
        );
        expect(calls, [_first, _second]);
        gates[_second]!.complete();
        final review = await second;
        expect(review.imported, 1);
        expect(calls, [_first, _second, '$_second?format=xray']);
        review.discard();
        expect(client.subscriptions.single, same(_source));
        expect(client.profiles, isEmpty);
      }, createHttpClient: (_) => _DelayedFeed(calls, gates));
    },
  );
}
