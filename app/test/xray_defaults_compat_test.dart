import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, dynamic> _record(int i, Map<String, dynamic> defaults) => {
  'outbounds': [
    {
      'protocol': 'vless',
      'settings': {
        'address': '192.0.2.1',
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
      },
      'streamSettings': {
        'network': i.isEven ? 'tcp' : 'xhttp',
        'security': 'tls',
        'tlsSettings': {'serverName': 'edge$i.invalid'},
        if (i.isOdd) 'xhttpSettings': {'path': '/edge'},
      },
    },
    for (final protocol in ['freedom', 'blackhole'])
      {'protocol': protocol, 'tag': protocol, ...defaults},
  ],
};

void main() {
  test('Empty wrappers on trailing defaults preserve every VLESS URI', () {
    String feed(Map<String, dynamic> defaults) =>
        jsonEncode([for (var i = 0; i < 188; i++) _record(i, defaults)]);
    final baseline = parseSubscription(feed({})).profiles;
    final actual = parseSubscription(
      feed({'StreamSettings': {}, 'mux': {}, 'settings': {}}),
    ).profiles;
    expect(actual, hasLength(188));
    expect(actual.map((p) => p.uri), baseline.map((p) => p.uri));
    for (final (i, profile) in actual.indexed) {
      expect(profile.sni, 'edge$i.invalid');
    }
  });

  test('Rejects configured, malformed or repeated trailing wrappers', () {
    for (final key in ['streamSettings', 'mux']) {
      for (final fields in [
        {
          key: key == 'mux' ? {'enabled': true} : {'security': 'tls'},
        },
        {
          key: {'unknown': null},
        },
        {key: []},
        {key: {}, key.toUpperCase(): {}},
      ]) {
        final body = jsonEncode([_record(0, {}), _record(1, fields)]);
        expect(() => parseSubscription(body), throwsFormatException);
      }
      final duplicate = jsonEncode(_record(1, {key: {}}))
          .replaceFirst('"$key":{}', '"$key":{},"$key":{}');
      expect(() => parseSubscription(duplicate), throwsFormatException);
    }
  });
}
