import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, Object> _out(String tag, {String? remarks, bool xhttp = false}) => {
  'tag': tag,
  'remarks': ?remarks,
  'protocol': 'vless',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'network': xhttp ? 'xhttp' : 'tcp',
    if (xhttp) 'xhttpSettings': {'path': '/edge', 'host': 'edge.invalid'},
    'security': 'tls',
    'tlsSettings': {'serverName': 'front.invalid'},
  },
};

void main() {
  for (final single in [true, false]) {
    test('94 regions behind shared transport remarks (single=$single)', () {
      final rows = <Object>[];
      for (var i = 0; i < 94; i++) {
        final region = '🇯🇵 %2F $i';
        final outs = [
          for (final transport in ['TCP', 'XHTTP'])
            {
              ..._out(
                single ? region : transport,
                remarks: transport,
                xhttp: transport == 'XHTTP',
              ),
              'name': single ? 'Common' : region,
            },
        ];
        for (final batch in single ? outs.map((out) => [out]) : [outs]) {
          rows.add({
            'remarks': 'Provider',
            'name': 'Common',
            'outbounds': batch,
          });
        }
      }
      rows.add(rows.first);
      Map<(String, String), String> imported(List<Object> batch) {
        final result = parseSubscription(
          jsonEncode(batch),
          subscriptionId: 'p',
        );
        expect(result.received, single ? 189 : 190);
        expect(result.profiles, hasLength(188));
        expect(result.profiles.map((p) => p.id).toSet(), hasLength(188));
        return {
          for (final p in result.profiles)
            (p.name, Uri.parse(p.uri).queryParameters['type']!): p.id,
        };
      }

      final current = imported(rows);
      expect(current.keys, [
        for (var i = 0; i < 94; i++)
          for (final transport in ['TCP', 'XHTTP'])
            (
              'Provider · ${single ? '' : '$transport · '}🇯🇵 %2F $i',
              transport.toLowerCase(),
            ),
      ]);
      expect(imported(rows.reversed.toList()), current);
    });
  }

  test('The profile limit still applies before resolving repeated names', () {
    final rows = [
      for (var i = 0; i < maxProfiles; i++)
        {
          'remarks': 'Provider',
          'outbounds': [_out('Region %2F $i', remarks: 'TCP')],
        },
    ];
    final current = parseSubscription(jsonEncode(rows));
    expect(current.profiles.map((p) => p.id).toSet(), hasLength(maxProfiles));
    rows.add(rows.first);
    expect(() => parseSubscription(jsonEncode(rows)), throwsFormatException);
  });

  test('Literal separators stay distinct from multiple levels of labels', () {
    final rows = [
      for (final (remarks, tag) in [
        ('West', 'A'),
        ('West', 'B'),
        ('West · A', 'proxy'),
        ('West', 'A'),
      ])
        {
          'remarks': 'Provider',
          'outbounds': [_out(tag, remarks: remarks)],
        },
    ];
    final current = parseSubscription(jsonEncode(rows));
    expect(current.profiles.map((p) => p.name).toSet(), {
      'Provider · West · A',
      'Provider · West · A (2)',
      'Provider · West · B',
    });
    final reordered = parseSubscription(jsonEncode(rows.reversed.toList()));
    expect(
      {for (final p in reordered.profiles) p.name: p.id},
      {for (final p in current.profiles) p.name: p.id},
    );
  });

  test(
    'an absent display field cannot swallow a named variant of a profile',
    () {
      for (final tag in [null, 'proxy']) {
        final rows = <Object>[
          for (var i = 0; i < 94; i++)
            for (final named in [false, true])
              {
                ...(_out('proxy', remarks: 'TCP')..remove('tag')),
                'tag': ?tag,
                if (named) 'name': 'North $i',
                'streamSettings': {
                  'network': 'tcp',
                  'security': 'tls',
                  'tlsSettings': {'serverName': 's$i.invalid'},
                },
              },
        ];
        final data = parseSubscription(jsonEncode(rows), subscriptionId: 'p');
        expect(data.profiles, hasLength(188));
        expect(data.profiles.map((p) => p.sni).toSet(), hasLength(94));
        expect(data.profiles.first.name, 'TCP');
        expect(data.profiles.last.name, 'TCP · North 93');
        final reversed = parseSubscription(
          jsonEncode(rows.reversed.toList()),
          subscriptionId: 'p',
        );
        expect(
          reversed.profiles.map((p) => p.id),
          data.profiles.reversed.map((p) => p.id),
        );
      }
    },
  );

  test('bare rows and local tags share the same collision domain', () {
    final result = parseSubscription(
      jsonEncode([
        {..._out('proxy', remarks: 'TCP'), 'name': 'North'},
        {
          'outbounds': [
            {..._out('TCP'), 'name': 'South'},
            _out('Backup'),
          ],
        },
      ]),
    );
    expect(result.profiles.map((p) => p.name), [
      'TCP · North',
      'TCP · South',
      'Backup',
    ]);
  });

  for (final bare in [true, false]) {
    test('outbound labels survive even without a group name (bare=$bare)', () {
      final rows = <Object>[
        for (final region in ['North', 'South', 'North'])
          for (final transport in ['TCP', 'XHTTP'])
            if (bare)
              _out(region, remarks: transport, xhttp: transport == 'XHTTP')
            else
              {
                'outbounds': [
                  _out(region, remarks: transport, xhttp: transport == 'XHTTP'),
                ],
              },
      ];
      final data = parseSubscription(jsonEncode(rows), subscriptionId: 'p');
      expect(data.received, 6);
      expect(data.profiles.map((p) => p.name), [
        'TCP · North',
        'XHTTP · North',
        'TCP · South',
        'XHTTP · South',
      ]);
      expect(data.profiles.every((p) => p.sni == 'front.invalid'), isTrue);
    });
  }

  test('unlabelled groups keep distinct names behind repeated local tags', () {
    final data = parseSubscription(
      jsonEncode([
        for (final region in ['North', 'South', 'North'])
          {
            'outbounds': [
              _out('TCP', remarks: region),
              _out('XHTTP', remarks: region, xhttp: true),
            ],
          },
      ]),
    );
    expect(data.profiles.map((p) => p.name), [
      'TCP · North',
      'XHTTP · North',
      'TCP · South',
      'XHTTP · South',
    ]);
  });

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
