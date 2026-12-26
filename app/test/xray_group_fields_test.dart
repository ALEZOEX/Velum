import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _id = '00000000-0000-4000-8000-000000000001';
const _path = '/Case+Sensitive?a=%2F&b=3';

Map<String, dynamic> _out(int i, {bool defaults = true}) {
  final reality = i.isOdd;
  final xhttp = i > 1;
  return {
    'Tag': 'Server $i',
    'Protocol': 'vless',
    'Settings': {
      'VNext': [
        {
          'Address': '192.0.2.1',
          'Port': 443,
          'Users': [
            {'ID': _id, 'Encryption': 'none'},
          ],
        },
      ],
    },
    'Mux': {'Enabled': false, 'Concurrency': 8},
    'StreamSettings': {
      'Network': xhttp ? 'xhttp' : 'tcp',
      'Security': reality ? 'reality' : 'tls',
      if (reality)
        'REALITYSettings': {
          'ServerName': 'Front$i.invalid',
          'Fingerprint': 'chrome',
          'Password': _key,
          if (defaults) 'SpiderX': '/',
        }
      else
        'TLSSettings': {
          'ServerName': 'Front$i.invalid',
          'ALPN': defaults ? 'h2,http/1.1' : ['h2', 'http/1.1'],
        },
      if (xhttp)
        'XHTTPSettings': {
          'Host': 'cdn.invalid:8443',
          'Path': _path,
          'Mode': 'stream-up',
          if (defaults) ...{'Headers': {}, 'Extra': {}},
        }
      else
        'TCPSettings': {
          'Header': {'type': 'none'},
          if (defaults) 'AcceptProxyProtocol': false,
        },
    },
  };
}

void main() {
  test(
    'Mixed groups retain TLS identity and IDs with explicit Xray defaults',
    () {
      String body(bool defaults) => jsonEncode({
        'Outbounds': [
          for (var i = 0; i < 4; i++) _out(i, defaults: defaults),
          {'Protocol': 'freedom', 'Tag': 'direct'},
        ],
      });
      final before = parseSubscription(body(false), subscriptionId: 'provider');
      final after = parseSubscription(body(true), subscriptionId: 'provider');
      expect(after.profiles, hasLength(4));
      expect(after.profiles.map((p) => p.id), before.profiles.map((p) => p.id));
      for (final (i, profile) in after.profiles.indexed) {
        final query = Uri.parse(profile.uri).queryParameters;
        expect(profile.name, 'Server $i');
        expect(profile.sni, 'Front$i.invalid');
        expect(query['sni'], profile.sni);
        expect(query['pbk'], i.isOdd ? _key : null);
        expect(query['alpn'], i.isEven ? 'h2,http/1.1' : null);
        expect(query['host'], i > 1 ? 'cdn.invalid:8443' : null);
        expect(query['path'], i > 1 ? _path : null);
        expect(query['mode'], i > 1 ? 'stream-up' : null);
      }
    },
  );

  test(
    'Collisions and meaningful settings abort mixed imports without leaks',
    () {
      for (final bad in [
        _out(2)..['streamSettings'] = {},
        _out(2)..['Mux']['enabled'] = true,
        _out(2)..['Settings']['VNext'][0]['Users'][0]['id'] = _id,
        _out(2)
          ..['StreamSettings']['TLSSettings']['serverNAME'] = 'private.invalid',
        _out(2)..['StreamSettings']['TLSSettings']['ALPN'] = 'h2,FROMMITM',
        _out(2)..['StreamSettings']['TLSSettings']['ALPN'] = 'h2,,http/1.1',
        _out(2)..['StreamSettings']['TLSSettings']['UseSystemCA'] = true,
        _out(0)
          ..['StreamSettings']['TCPSettings']['AcceptProxyProtocol'] = true,
        _out(0)..['StreamSettings']['TCPSettings']['Header'] = {'Type': 'none'},
        _out(3)..['StreamSettings']['REALITYSettings']['SpiderX'] = '/private',
        _out(3)..['StreamSettings']['REALITYSettings']['serverName'] = '',
        _out(3)..['StreamSettings']['XHTTPSettings']['path'] = '/private',
        _out(3)
          ..['StreamSettings']['XHTTPSettings']['Extra'] = {
            'downloadSettings': {},
          },
        _out(3)
          ..['StreamSettings']['XHTTPSettings']['Headers'] = {
            'Host': 'private.invalid',
          },
        {
          'Outbounds': [_out(1)],
          'DNS': {},
        },
        {
          'Outbounds': [_out(1)],
          'Routing': {},
        },
        {
          'Outbounds': [_out(1)],
          'outbounds': [_out(2)],
        },
      ]) {
        expect(
          () => parseSubscription(jsonEncode([_out(0), bad])),
          throwsA(
            isA<FormatException>().having(
              (e) => e.toString(),
              'redacted error',
              allOf(
                contains('2 из 2'),
                isNot(contains('private')),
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
