import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/xray_subscription.dart';

void main() {
  const id = 'a4d822f6-8379-4da3-b1aa-2db16329ce34';
  final key = base64Url.encode(List.generate(32, (x) => x)).replaceAll('=', '');
  Map<String, dynamic> item({
    bool xhttp = true,
    bool reality = true,
    String? name,
  }) => {
    'remarks': name ?? 'Север | TCP',
    'outbounds': [
      {
        'protocol': 'vless',
        'tag': 'proxy',
        'settings': {
          'vnext': [
            {
              'address': '2001:db8::1',
              'port': 443,
              'users': [
                {
                  'id': id,
                  'encryption': 'none',
                  if (!xhttp) 'flow': 'xtls-rprx-vision',
                },
              ],
            },
          ],
        },
        'streamSettings': {
          'network': xhttp ? 'xhttp' : 'tcp',
          if (xhttp)
            'xhttpSettings': {
              'mode': 'stream-up',
              'path': '/test?v=1&x=3',
              'host': 'cdn.example.org',
            },
          'security': reality ? 'reality' : 'tls',
          if (reality)
            'realitySettings': {
              'serverName': 'front.example.org',
              'publicKey': key,
              'shortId': '0123',
              'fingerprint': 'chrome',
            }
          else
            'tlsSettings': {
              'serverName': 'edge.example.org',
              'alpn': ['h2', 'http/1.1'],
            },
        },
      },
      {'tag': 'direct', 'protocol': 'freedom', 'settings': <String, dynamic>{}},
    ],
  };

  test('Extracts TCP Vision, XHTTP Reality and XHTTP TLS with independent SNI, Host and address', () {
    final uris = xrayLinks(
      jsonEncode([item(xhttp: false), item(), item(reality: false)]),
    ).map(Uri.parse).toList();
    expect(uris.first.queryParameters['flow'], 'xtls-rprx-vision');
    expect(uris.first.host, '2001:db8::1');
    expect(uris.first.port, 443);
    expect(uris.first.userInfo, id);
    expect(uris.first.queryParameters['sni'], 'front.example.org');
    final q = uris[1].queryParameters;
    expect(q['type'], 'xhttp');
    expect(q['pbk'], key);
    expect(q['sid'], '0123');
    expect(q['host'], 'cdn.example.org');
    expect(q['path'], '/test?v=1&x=3');
    expect(q['mode'], 'stream-up');
    expect(q['sni'], 'front.example.org');
    expect(uris.last.queryParameters['alpn'], 'h2,http/1.1');
    expect(uris.last.queryParameters['sni'], 'edge.example.org');
  });
  test('Does not silently ignore untranslatable behavior, leak data or return a partial list', () {
    for (final field in ['inbounds', 'dns', 'routing', 'api', 'transport']) {
      final altered = item()..[field] = {'secret': 'private.invalid'};
      expect(
        () => xrayLinks(jsonEncode([item(), altered])),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'index',
            allOf(
              contains('2 из 2'),
              isNot(contains('private')),
              isNot(contains(id)),
            ),
          ),
        ),
      );
    }
    for (final change in [
      'allowInsecure',
      'pinnedPeerCertificateChainSha256',
    ]) {
      final insecure = item(reality: false);
      insecure['outbounds'][0]['streamSettings']['tlsSettings'][change] = true;
      expect(() => xrayLinks(jsonEncode(insecure)), throwsFormatException);
    }
    final chain = item();
    chain['outbounds'].add(chain['outbounds'].first);
    expect(() => xrayLinks(jsonEncode(chain)), throwsFormatException);
    final unsupported = item();
    unsupported['outbounds'][0]['streamSettings']['xhttpSettings']['extra'] =
        'sensitive';
    expect(() => xrayLinks(jsonEncode(unsupported)), throwsFormatException);
  });
}
