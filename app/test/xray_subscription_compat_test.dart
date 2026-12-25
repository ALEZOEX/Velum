import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _path = '/a%2Fb?x=1&y=hello+world';

Map<String, dynamic> _outbound(
  String sni, {
  bool reality = false,
  bool nested = false,
}) {
  const peer = {'address': '192.0.2.1', 'port': 8443};
  const user = {'id': _id, 'encryption': 'none'};
  return {
    'protocol': 'vless',
    'tag': 'proxy',
    'settings': nested
        ? {
            'vnext': [
              {
                ...peer,
                'users': [user],
              },
            ],
          }
        : {...peer, ...user},
    'streamSettings': {
      'network': 'xhttp',
      'xhttpSettings': {
        'host': 'cdn.invalid:443',
        'mode': 'stream-up',
        'path': _path,
      },
      'security': reality ? 'reality' : 'tls',
      if (reality)
        'realitySettings': {
          'serverName': sni,
          'fingerprint': 'chrome',
          'password': _key,
          'shortId': '00ab',
        }
      else
        'tlsSettings': {
          'serverName': sni,
          'alpn': ['h2', 'http/1.1'],
          'allowInsecure': false,
        },
    },
  };
}

void main() {
  test('Flat and nested VLESS settings preserve every XHTTP SNI and ID', () {
    final rows = List.generate(
      maxProfiles,
      (i) => _outbound('s$i.invalid', reality: i.isOdd, nested: i % 3 == 0),
    );
    final body = base64.encode(utf8.encode(jsonEncode(rows)));
    final result = parseSubscription(body, subscriptionId: 'test');
    expect(result.received, maxProfiles);
    expect(result.profiles, hasLength(maxProfiles));
    expect(result.profiles.map((p) => p.id).toSet(), hasLength(maxProfiles));
    for (final (i, profile) in result.profiles.indexed) {
      final uri = Uri.parse(profile.uri);
      expect(uri.host, '192.0.2.1');
      expect(uri.port, 8443);
      expect(uri.userInfo, _id);
      expect(profile.sni, 's$i.invalid');
      expect(uri.queryParameters, {
        'type': 'xhttp',
        'security': i.isOdd ? 'reality' : 'tls',
        'encryption': 'none',
        'sni': 's$i.invalid',
        'host': 'cdn.invalid:443',
        'mode': 'stream-up',
        'path': _path,
        if (i.isOdd) ...{
          'fp': 'chrome',
          'pbk': _key,
          'sid': '00ab',
        } else
          'alpn': 'h2,http/1.1',
      });
    }
  });

  test('Changing only the VLESS settings layout keeps the same profile', () {
    final result = parseSubscription(
      jsonEncode([
        _outbound('same.invalid'),
        _outbound('same.invalid', nested: true),
      ]),
    );
    expect(result.received, 2);
    expect(result.profiles, hasLength(1));
  });

  test(
    'Ambiguous or unsupported flat settings abort the whole import safely',
    () {
      final valid = _outbound('first.invalid', nested: true);
      for (final bad in [
        _outbound('second.invalid')
          ..['settings']['vnext'] = valid['settings']['vnext'],
        _outbound('second.invalid')..['settings']['encryption'] = 'unsupported',
        _outbound('second.invalid')..['settings']['reverse'] = {'tag': 'proxy'},
        _outbound('second.invalid')..['settings']['flow'] = 'xtls-rprx-vision',
        _outbound('second.invalid')
          ..['streamSettings']['tlsSettings']['allowInsecure'] = true,
        _outbound('second.invalid')
          ..['streamSettings']['tlsSettings']['pinnedPeerCertSha256'] = _key,
        _outbound('second.invalid', reality: true)
          ..['streamSettings']['realitySettings']['serverName'] = '',
      ]) {
        expect(
          () => parseSubscription(jsonEncode([valid, bad])),
          throwsA(
            isA<FormatException>().having(
              (error) => error.toString(),
              'redacted error',
              allOf(
                contains('2 из 2'),
                isNot(contains(_id)),
                isNot(contains(_key)),
              ),
            ),
          ),
        );
      }
    },
  );
}
