import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, Object> _out(String tag, {String? remarks}) => {
  'tag': tag,
  'remarks': ?remarks,
  'protocol': 'vless',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'network': 'tcp',
    'security': 'tls',
    'tlsSettings': {'serverName': 'front.invalid'},
  },
};

void main() {
  test('Shared record titles keep distinct outbound names at one endpoint', () {
    final rows = [
      for (final name in ['🇫🇮 %20', '🇫🇮 %20', '🇫🇮 %2520'])
        {
          'remarks': 'Shared',
          'outbounds': [_out('proxy', remarks: name)],
        },
      _out('Shared · 🇫🇮 %20'),
    ];
    for (final provider in [null, 'provider']) {
      Map<String, String> imported(List<Object> batch) {
        final result = parseSubscription(
          jsonEncode(batch),
          subscriptionId: provider,
        );
        expect(result.received, batch.length);
        expect(result.profiles, hasLength(batch.length - 1));
        return {for (final p in result.profiles) p.name: p.id};
      }

      final current = imported(rows);
      expect(current.keys, [
        'Shared · 🇫🇮 %20 (2)',
        'Shared · 🇫🇮 %2520',
        'Shared · 🇫🇮 %20',
      ]);
      expect(imported(rows.reversed.toList()), current);
      expect(imported([rows.first, rows.first]).keys, ['Shared']);
    }
  });

  test('A shared record title preserves distinct single outbound tags', () {
    final rows = [
      for (final tag in ['North', 'South', 'North'])
        {
          'remarks': 'Shared',
          'outbounds': [_out(tag)],
        },
    ];
    for (final provider in [null, 'provider']) {
      Map<String, String> imported(List<Object> batch) {
        final result = parseSubscription(
          jsonEncode(batch),
          subscriptionId: provider,
        );
        expect(result.profiles, hasLength(2));
        return {for (final p in result.profiles) p.name: p.id};
      }

      final current = imported(rows);
      expect(current.keys, ['Shared · North', 'Shared · South']);
      expect(imported([rows[1], rows[0], rows[2]]), current);
    }
  });

  test('Repeated tags in identically titled groups keep local subtitles', () {
    final rows = [
      for (final name in ['North', 'South', 'North'])
        {
          'remarks': 'Shared',
          'outbounds': [_out('TCP', remarks: name), _out('Backup')],
        },
    ];
    final result = parseSubscription(jsonEncode(rows));
    final reordered = parseSubscription(
      jsonEncode([rows[1], rows[0], rows[2]]),
    );
    expect(
      {for (final p in reordered.profiles) p.name: p.id},
      {for (final p in result.profiles) p.name: p.id},
    );
    expect(result.received, 6);
    expect(result.profiles.map((p) => p.name), [
      'Shared · TCP · North',
      'Backup',
      'Shared · TCP · South',
    ]);
  });
}
