import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, dynamic> _out(String tag, String sni, {String? host}) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
    'encryption': 'none',
  },
  'streamSettings': {
    if (host == null) ...{
      'network': 'tcp',
      'security': 'reality',
      'realitySettings': {
        'serverName': sni,
        'publicKey': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        'fingerprint': 'chrome',
      },
    } else ...{
      'network': 'xhttp',
      'security': 'tls',
      'tlsSettings': <String, dynamic>{'serverName': sni},
      'xhttpSettings': {'host': host, 'path': '/edge'},
    },
  },
};

void main() {
  test('Explicit defaults keep each provider’s SNI, Host, label and ID', () {
    final a = _out('North', 'a.invalid');
    final b = _out('South', 'b.invalid', host: 'http.invalid');
    final c = _out('proxy', 'b.invalid', host: 'other.invalid');
    final raw = [
      {
        'outbounds': [a, b],
      },
      {
        'remarks': 'East',
        'outbounds': [c],
      },
    ];
    final baseline = jsonEncode(raw);
    final ids = <String>{};
    void check() {
      for (final provider in ['first', 'second']) {
        final before = parseSubscription(baseline, subscriptionId: provider);
        final after = parseSubscription(
          base64.encode(utf8.encode(jsonEncode(raw))),
          subscriptionId: provider,
        );
        expect(
          after.profiles.map((p) => p.id),
          before.profiles.map((p) => p.id),
        );
        expect(after.profiles.map((p) => p.name), ['North', 'South', 'East']);
        expect(after.profiles.map((p) => p.sni), [
          'a.invalid',
          'b.invalid',
          'b.invalid',
        ]);
        expect(
          after.profiles.map((p) => Uri.parse(p.uri).queryParameters['host']),
          [null, 'http.invalid', 'other.invalid'],
        );
        ids.addAll(after.profiles.map((p) => p.id));
      }
      expect(ids, hasLength(6));
    }

    a['streamSettings']['realitySettings']['mldsa65Verify'] = '';
    check();
    b['streamSettings']['tlsSettings']['disableSystemRoot'] = false;
    c['streamSettings']['tlsSettings']['enableSessionResumption'] = false;
    check();
    a['targetStrategy'] = 'AsIs';
    check();
  });

  test('Active options and conflicting defaults reject the whole batch', () {
    final a = _out('North', 'a.invalid');
    final b = _out('South', 'b.invalid', host: 'http.invalid');
    for (final invalid in [
      _out('Bad', 'c.invalid')..['targetStrategy'] = 'UseIP',
      _out('Bad', 'c.invalid')
        ..['streamSettings']['realitySettings']['mldsa65Verify'] = 'key',
      for (final key in [
        'disableSystemRoot',
        'enableSessionResumption',
        'allowInsecure',
        'unknown',
      ])
        _out('Bad', 'c.invalid', host: 'http.invalid')
          ..['streamSettings']['tlsSettings'][key] = true,
      _out('Bad', 'c.invalid', host: 'http.invalid')
        ..['streamSettings']['tlsSettings']['disableSystemRoot'] = true
        ..['streamSettings']['tlsSettings']['DisableSystemRoot'] = false,
    ]) {
      expect(
        () => parseSubscription(
          jsonEncode({
            'outbounds': [a, b, invalid],
          }),
        ),
        throwsFormatException,
      );
    }
  });
}
