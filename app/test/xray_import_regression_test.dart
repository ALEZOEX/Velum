import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/xray_subscription.dart';

const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _direct = {'protocol': 'freedom', 'tag': 'direct'};
const _block = {'protocol': 'blackhole', 'tag': 'block', 'settings': {}};

Map<String, dynamic> _out(String tag, {bool tls = false}) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
    'encryption': 'none',
  },
  'streamSettings': {
    'network': 'xhttp',
    'security': tls ? 'tls' : 'reality',
    if (tls)
      'tlsSettings': {'serverName': 'tls.invalid'}
    else
      'realitySettings': {
        'serverName': 'front.invalid',
        'publicKey': _key,
        'shortId': '00ab',
        'fingerprint': 'chrome',
      },
    'xhttpSettings': {
      'host': tls ? 'tls-cdn.invalid' : 'cdn.invalid:8443',
      'path': '/test%2F?a=1&b=+',
      'mode': 'stream-up',
    },
  },
};

void main() {
  test('Checks explicit TLS names separately from the XHTTP Host and port', () {
    for (final tls in [false, true]) {
      final out = _out('Example', tls: tls);
      final fields =
          out['streamSettings'][tls ? 'tlsSettings' : 'realitySettings'];
      for (final name in ['Front.invalid.', '2001:db8::1', '192.0.2.3']) {
        fields['serverName'] = name;
        final profile = parseSubscription(jsonEncode(out)).profiles.single;
        expect(profile.sni, name);
        expect(
          Uri.parse(profile.uri).queryParameters['host'],
          tls ? 'tls-cdn.invalid' : 'cdn.invalid:8443',
        );
      }
      for (final name in [
        'front.invalid:443',
        'front..invalid',
        'fe80::1%eth0',
        ' ',
      ]) {
        fields['serverName'] = name;
        expect(
          () => parseSubscription(jsonEncode(out)),
          throwsFormatException,
          reason: name,
        );
      }
      fields.remove('serverName');
      if (tls) {
        final profile = parseSubscription(jsonEncode(out)).profiles.single;
        expect(Uri.parse(profile.uri).queryParameters, isNot(contains('sni')));
      } else {
        expect(() => parseSubscription(jsonEncode(out)), throwsFormatException);
      }
    }
  });

  test('Keeps each tagged outbound and its own XHTTP parameters', () {
    final raw = jsonEncode({
      'remarks': 'Group',
      'outbounds': [_out('North'), _out('South', tls: true), _direct, _block],
    });
    final result = parseSubscription(
      base64.encode(utf8.encode(raw)),
      subscriptionId: 'test',
    );
    expect(result.received, 2);
    expect(result.profiles.map((p) => p.name), ['North', 'South']);
    expect(result.profiles.map((p) => p.sni), ['front.invalid', 'tls.invalid']);
    for (final (i, profile) in result.profiles.indexed) {
      final uri = Uri.parse(profile.uri);
      expect(uri.host, '192.0.2.1');
      expect(uri.queryParameters, {
        'type': 'xhttp',
        'security': i == 0 ? 'reality' : 'tls',
        'encryption': 'none',
        'sni': profile.sni,
        'host': i == 0 ? 'cdn.invalid:8443' : 'tls-cdn.invalid',
        'path': '/test%2F?a=1&b=+',
        'mode': 'stream-up',
        if (i == 0) ...{'pbk': _key, 'sid': '00ab', 'fp': 'chrome'},
      });
    }
  });

  test('Preserves single-profile names and separate tags on one server', () {
    final north = _out('North')..['remarks'] = 'Legacy';
    final result = parseSubscription(
      jsonEncode([
        north,
        {
          'remarks': 'Original',
          'outbounds': [north, _direct],
        },
        {
          'remarks': 'Group',
          'outbounds': [north, _out('South'), _out('South%20#1')],
        },
      ]),
    );
    expect(result.profiles.map((p) => p.name), [
      'Legacy',
      'Original',
      'North',
      'South',
      'South%20#1',
    ]);
    expect(result.profiles.map((p) => p.id).toSet(), hasLength(5));
  });

  test('Literal percent escapes in JSON names keep separate profiles', () {
    final raw = jsonEncode([
      _out('North 1'),
      {
        'remarks': 'North%201',
        'outbounds': [_out('North'), _direct],
      },
      _out('North%201'),
    ]);
    for (final subscriptionId in [null, 'provider']) {
      final result = parseSubscription(raw, subscriptionId: subscriptionId);
      expect(result.received, 3);
      expect(result.profiles.map((p) => p.name), ['North 1', 'North%201']);
      expect(result.profiles.map((p) => p.id).toSet(), hasLength(2));
    }
  });

  test('Counts all VLESS outbounds before deduplication across groups', () {
    final group = {
      'outbounds': [
        for (var i = 0; i < maxProfiles; i++) _out('Server $i'),
        _direct,
        _block,
      ],
    };
    expect(xrayLinks(jsonEncode(group)), hasLength(maxProfiles));
    expect(
      () => xrayLinks(jsonEncode([group, _out('Server 0')])),
      throwsFormatException,
    );
  });

  test('Rejects an ambiguous or chained group without leaking credentials', () {
    final a = _out('First');
    final b = _out('Second');
    final valid = {
      'outbounds': [a, b],
    };
    for (final invalid in [
      for (final items in [
        [a, a],
        [a, _out(' ')],
        [a, _out('direct'), _direct],
        [_direct, a, b],
        [a, _block, b],
        [
          a,
          b,
          {
            ..._direct,
            'settings': {'redirect': 'private.invalid'},
          },
        ],
        [
          a,
          _out('Second')..['proxySettings'] = {'tag': 'First'},
        ],
        [
          a,
          _out('Second')
            ..['streamSettings']['sockopt'] = {'dialerProxy': 'First'},
        ],
        [
          a,
          _out('Second')
            ..['streamSettings']['realitySettings']['serverName'] = '',
        ],
      ])
        {'outbounds': items},
      for (final key in ['routing', 'balancers', 'policy']) {...valid, key: {}},
    ]) {
      expect(
        () => parseSubscription(jsonEncode([valid, invalid])),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'redacted JSON record index',
            allOf(
              contains('2 из 2'),
              isNot(contains(_key)),
              isNot(contains('private.invalid')),
            ),
          ),
        ),
      );
    }
  });
}
