import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/models.dart';

Map<String, Object> _config(int index) => {
  'remarks': 'node-$index',
  'outbounds': [
    {
      'protocol': 'vless',
      'settings': {
        'address': '192.0.2.1',
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
      },
      'streamSettings': {
        'network': index.isEven ? 'tcp' : 'xhttp',
        if (index.isOdd) 'xhttpSettings': {'path': '/stream'},
        'security': index % 3 == 0 ? 'tls' : 'reality',
        if (index % 3 == 0)
          'tlsSettings': {'serverName': 'south$index.invalid'}
        else
          'realitySettings': {
            'serverName': 'north$index.invalid',
            'publicKey': 'A' * 43,
            'shortId': 'abcd',
            'fingerprint': 'chrome',
          },
      },
    },
  ],
};

void main() {
  test('Xray batches share order, identity and duplicate accounting', () {
    final rows = List.generate(188, _config);
    final batch = [
      jsonEncode(rows.sublist(0, 2)),
      jsonEncode(rows[2]),
      jsonEncode(rows.sublist(3)),
      jsonEncode(rows.last),
    ].join('\r\n\r\n');
    final flat = parseSubscription(jsonEncode(rows), subscriptionId: 'source');
    for (final encoded in [false, true]) {
      final result = parseSubscription(
        encoded ? base64.encode(utf8.encode(batch)) : batch,
        subscriptionId: 'source',
      );
      expect(result.received, 189);
      expect(result.profiles, hasLength(188));
      expect(result.profiles.map((p) => p.id), flat.profiles.map((p) => p.id));
      expect(result.profiles.last.sni, 'north187.invalid');
      expect(
        result.format,
        encoded ? SubscriptionFormat.encodedXray : SubscriptionFormat.xray,
      );
    }
  });

  test('Invalid batches cancel the import, including later settings', () {
    final first = jsonEncode([_config(0)]);
    for (final invalid in [
      '[]',
      '{}',
      '{"remarks":"private",${jsonEncode(_config(1)).substring(1)}',
      jsonEncode({..._config(1), 'routing': {}}),
      jsonEncode([
        [_config(1)],
      ]),
      jsonEncode(List.filled(maxProfiles, _config(1))),
    ]) {
      expect(
        () => parseSubscription('$first\n$invalid\n$first'),
        throwsFormatException,
      );
    }
  });
}
