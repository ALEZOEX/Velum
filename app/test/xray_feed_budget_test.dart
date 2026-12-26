import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, dynamic> _record(int i) => {
  'remarks': 'Франкфурт • XHTTP $i',
  'log': {'loglevel': 'warning'},
  'inbounds': [],
  'routing': {'rules': []},
  'outbounds': [
    {
      'tag': 'proxy',
      'protocol': 'vless',
      'targetStrategy': 'AsIs',
      'settings': {
        'vnext': [
          {
            'address': 'edge-$i.example.invalid',
            'port': 443,
            'users': [
              {
                'id': '00000000-0000-4000-8000-000000000001',
                'email': 'subscriber@example.invalid',
                'encryption': 'none',
                'flow': '',
                'level': 0,
              },
            ],
          },
        ],
      },
      'streamSettings': {
        'network': 'xhttp',
        'security': 'reality',
        'realitySettings': {
          'show': false,
          'fingerprint': 'chrome',
          'serverName': 'origin-$i.example.invalid',
          'publicKey': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          'shortId': '0123456789abcdef',
          'spiderX': '/',
        },
        'xhttpSettings': {
          'mode': 'auto',
          'host': 'cdn.example.invalid',
          'path': '/stream/$i',
          'headers': {},
        },
      },
      'mux': {
        'enabled': false,
        'concurrency': 8,
        'xudpConcurrency': 16,
        'xudpProxyUDP443': 'reject',
      },
    },
    {'tag': 'direct', 'protocol': 'freedom', 'settings': {}},
    {'tag': 'block', 'protocol': 'blackhole', 'settings': {}},
  ],
};

void main() {
  test('One Base64 Xray feed preserves all 188 full XHTTP records', () {
    final records = List.generate(188, _record);
    final formatted = const JsonEncoder.withIndent('        ').convert(records);
    final encoded = base64.encode(utf8.encode(formatted));
    final result = parseSubscription(encoded, subscriptionId: 'merged');
    expect(result.received, 188);
    expect(result.profiles.map((p) => p.id).toSet(), hasLength(188));
    for (final (i, profile) in result.profiles.indexed) {
      expect(profile.subscriptionId, 'merged');
      expect(profile.name, 'Франкфурт • XHTTP $i');
      expect(profile.sni, 'origin-$i.example.invalid');
      expect(Uri.parse(profile.uri).queryParameters['path'], '/stream/$i');
    }
  });

  test('Base64 expansion can exceed the byte budget at the profile limit', () {
    final records = List.generate(maxProfiles, _record);
    final formatted = const JsonEncoder.withIndent('  ').convert(records);
    final encoded = base64.encode(utf8.encode(formatted));
    expect(utf8.encode(formatted).length, lessThan(maxImportBytes));
    expect(encoded.length, greaterThan(maxImportBytes));
    expect(
      parseSubscription(formatted, subscriptionId: 'merged').profiles,
      hasLength(maxProfiles),
    );
    expect(
      () => parseSubscription(encoded, subscriptionId: 'merged'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'Подписка больше 1 МБ.',
        ),
      ),
    );
  });
}
