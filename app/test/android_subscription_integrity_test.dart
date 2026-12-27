import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

String _full([String last = 'N2']) => jsonEncode([
  for (final i in [1, 2])
    {
      'remarks': i == 2 ? last : 'N1',
      'protocol': 'vless',
      'settings': {
        'address': 'node$i.invalid',
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
      },
      'streamSettings': {
        'security': 'tls',
        'tlsSettings': {'serverName': 'name$i.invalid'},
      },
    },
]);

class _Feed extends SubscriptionHttp {
  _Feed(super.body, [this.title = 'Compact']);
  final String title;
  @override
  Map<String, String> get responseHeaders => {'profile-title': title};
  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    final local = Uri.parse(subscriptionTestUrl);
    if (url.hasQuery) {
      return _Feed(
        _full(),
        'X' * 201,
      ).getUrl(local);
    }
    return super.getUrl(local);
  }
}

void main() {
  late Directory path;
  VelumClient open() {
    final c = VelumClient.android(
      directory: path,
      request: (_, _) async => {'state': 'disconnected'},
    )..state = 'disconnected';
    addTearDown(c.dispose);
    return c;
  }

  final rows = parseSubscription(_full(), fullXray: true).profiles;
  final a = rows.first.uri;
  final b = rows.last.uri;

  setUp(() async {
    path = await Directory.systemTemp.createTemp('velum-subscription-');
    addTearDown(() => path.delete(recursive: true));
  });

  Future<void> add(VelumClient client, String body) => HttpOverrides.runZoned(
    () => client.importText(subscriptionTestUrl),
    createHttpClient: (_) => _Feed(body),
  );

  test(
    'Android paste survives restart with literal percent sequences',
    () async {
      final c = open();
      await c.importText('trojan://fake@local.invalid:443#Manual');
      final short = base64.encode(utf8.encode(a));
      await HttpOverrides.runZoned(
        () => c.importText(subscriptionTestUrl),
        createHttpClient: (_) => ExpandedSubscriptionHttp(short, _full('North%0ASouth'), []),
      );
      expect(c.profiles, hasLength(3));
      final next = open();
      await next.initialize();
      expect(next.profiles, hasLength(3), reason: next.message);
      expect(next.profiles.last.name, 'North%0ASouth');
    },
  );

  test('same HTTP destination with only fragment changed', () async {
    final c = open();
    await add(c, a);
    await expectLater(
      HttpOverrides.runZoned(
        () => c.previewSubscriptionReplacement(
          c.subscriptions.single,
          '$subscriptionTestUrl#label',
        ),
        createHttpClient: (_) => _Feed(a),
      ),
      throwsFormatException,
    );
  });

  test('valid compact survives oversized Xray title', () async {
    final client = open();
    await add(client, base64.encode(utf8.encode(a)));
    expect(client.profiles, isNotEmpty);
  });

  test('hide survives query order change', () async {
    final client = open();
    await add(client, '$a\n$b');
    await client.hideSubscriptionProfile(client.profiles.first);
    final u = Uri.parse(a);
    final next = u
        .replace(query: u.query.split('&').reversed.join('&'))
        .toString();
    await HttpOverrides.runZoned(
      () => client.updateSubscription(client.subscriptions.single.id),
      createHttpClient: (_) => _Feed('$next\n$b'),
    );
    expect(client.profiles.map((p) => p.uri), [b]);
  });
}
