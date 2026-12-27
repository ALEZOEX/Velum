import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';
const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

String _link(int i) =>
    'vless://$_uuid@edge.invalid:443?sni=front-$i.invalid&path=%2Fa%26b'
    '&security=reality&pbk=$_key&type=xhttp&encryption=none#Node-$i';

Map<String, Object> _row(int i) => {
  'remarks': 'Node-$i',
  'protocol': 'vless',
  'settings': {'address': 'edge.invalid', 'port': 443, 'id': _uuid},
  'streamSettings': {
    'network': 'xhttp',
    'security': 'reality',
    'realitySettings': {'serverName': 'front-$i.invalid', 'publicKey': _key},
    'xhttpSettings': {'path': '/a&b'},
  },
};

class _Feed extends SubscriptionHttp {
  _Feed(super.body);

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    final suffix = body.startsWith('[') ? '?format=xray' : '';
    expect(url.toString(), '$subscriptionTestUrl$suffix');
    return super.getUrl(Uri.parse(subscriptionTestUrl));
  }
}

Future<void> _upgrade(
  List<String> links,
  List<Map<String, Object>> rows,
  void Function(VelumClient, String) verify,
) async {
  final directory = await Directory.systemTemp.createTemp('velum-query-');
  addTearDown(() => directory.delete(recursive: true));
  final client = VelumClient.android(
    directory: directory,
    request: (_, _) => fail('Unexpected platform call'),
  );
  addTearDown(() async {
    await client.shutdown();
    client.dispose();
  });
  var body = links.join('\n');
  await HttpOverrides.runZoned(() async {
    await client.importText(subscriptionTestUrl);
    expect(client.profiles, hasLength(links.length));
    await client.select(1);
    await client.rename(1, 'Home');
    await client.toggleFavorite(1);
    final active = client.profiles[1].fingerprint;
    client.state = 'running';
    client.status['activeProfile'] = active;
    body = jsonEncode(rows);
    final review = await client.previewSubscription(
      client.subscriptions.single,
      fullXray: true,
    );
    expect(review.imported, rows.length);
    await review.apply();
    expect(client.activeProfile, active);
    expect(client.activeProfileMismatch, isTrue);
    verify(client, active);
  }, createHttpClient: (_) => _Feed(body));
}

void main() {
  test(
    'four links expand to 188 Xray rows with reordered VLESS fields',
    () async {
      await _upgrade(
        List.generate(4, _link),
        List.generate(188, _row).reversed.toList(),
        (client, active) {
          final selected = client.profiles[client.selected];
          expect(selected.sni, 'front-1.invalid');
          expect(selected.name, 'Home');
          expect(
            client.profiles.where((p) => p.favorite).single,
            same(selected),
          );
          expect(selected.uri, contains('?type=xhttp&security=reality'));
          expect(selected.fingerprint, isNot(active));
        },
      );
    },
  );

  for (final (name, link) in [
    ('SNI', _link(1).replaceFirst('front-1', 'other')),
    ('path', _link(1).replaceFirst('%2Fa', '%2Fb')),
    ('key', _link(1).replaceFirst('pbk=A', 'pbk=B')),
    ('duplicate', _link(1).replaceFirst('?sni=', '?sni=other.invalid&sni=')),
    ('ambiguous', _link(1)),
    ('old aliases', _link(1)),
  ]) {
    test('no preference transfer for $name', () async {
      await _upgrade(
        [
          _link(0),
          link,
          if (name == 'old aliases') '${_link(1).split('#').first}#Alias',
        ],
        [
          _row(0),
          _row(1),
          if (name == 'ambiguous') {..._row(1), 'remarks': 'Alias'},
        ],
        (client, _) {
          expect(client.selected, 0);
          expect(
            client.profiles.any((p) => p.favorite || p.customName),
            isFalse,
          );
        },
      );
    });
  }
}
