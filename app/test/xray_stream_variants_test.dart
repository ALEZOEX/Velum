import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

Map<String, dynamic> _out(int i, Map<String, dynamic> stream) => {
  'protocol': 'vless',
  'remarks': 'Server $i',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': stream,
};

void main() {
  test('Mixed Xray spellings preserve all labels and SNI across refreshes', () {
    final ids = <String>{};
    for (final provider in ['a', 'b']) {
      String body(bool canonical) => jsonEncode([
        for (var i = 0; i < 94; i++)
          _out(i, {
            'network': canonical
                ? (i.isEven ? 'raw' : 'splithttp')
                : (i.isEven ? 'RAW' : 'SplitHTTP'),
            'security': canonical
                ? (i.isEven ? 'tls' : 'reality')
                : (i.isEven ? 'TLS' : 'REALITY'),
            if (i.isOdd) 'splithttpSettings': {'host': 'cdn.invalid'},
            (i.isEven ? 'tlsSettings' : 'realitySettings'): {
              (canonical ? 'serverName' : 'ServerName'): 'Front$i.invalid',
              if (i.isOdd) ...{
                'fingerprint': 'chrome',
                'publicKey': canonical || i % 4 == 1 ? _key : '',
                if (!canonical) 'password': i % 4 == 1 ? '' : _key,
              },
            },
          }),
      ]);
      final before = parseSubscription(body(true), subscriptionId: provider);
      final after = parseSubscription(body(false), subscriptionId: provider);
      expect(after.profiles, hasLength(94));
      expect(after.profiles.map((p) => p.id), before.profiles.map((p) => p.id));
      for (final (i, p) in after.profiles.indexed) {
        expect(ids.add(p.id), isTrue);
        expect(p.name, 'Server $i');
        expect(p.sni, 'Front$i.invalid');
        if (i.isOdd) expect(Uri.parse(p.uri).queryParameters['pbk'], _key);
      }
    }
  });

  test('Empty Reality aliases work independently of network spelling', () {
    for (final publicKey in ['', _key]) {
      final result = parseSubscription(
        jsonEncode(
          _out(0, {
            'security': 'reality',
            'realitySettings': {
              'serverName': 'front.invalid',
              'publicKey': publicKey,
              'password': publicKey.isEmpty ? _key : '',
            },
          }),
        ),
      );
      expect(
        Uri.parse(result.profiles.single.uri).queryParameters['pbk'],
        _key,
      );
    }
  });

  test('Conflicts and unsupported TLS options still abort the import', () {
    final collision = _out(0, {
      'security': 'TLS',
      'tlsSettings': {'serverName': 'front.invalid'},
      'TLSSettings': {},
    });
    expect(
      () => parseSubscription(jsonEncode(collision)),
      throwsFormatException,
    );
    for (final fields in [
      {'ServerName': ''},
      {'serverNAME': 'other.invalid'},
      {'password': 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA'},
      {'AllowInsecure': true},
      {'sni': 'other.invalid'},
    ]) {
      final body = jsonEncode([
        _out(0, {'security': 'tls'}),
        _out(1, {
          'security': 'reality',
          'realitySettings': {
            'serverName': 'front.invalid',
            'publicKey': _key,
            ...fields,
          },
        }),
      ]);
      expect(() => parseSubscription(body), throwsFormatException);
    }
  });
}
