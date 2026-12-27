import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

Map<String, dynamic> _node(String tag, int id) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': 'edge.invalid',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'security': 'tls',
    'tlsSettings': {'serverName': 's$id.invalid'},
  },
};

Map<String, dynamic> _mixed(List<Map<String, dynamic>> nodes) => {
  'remarks': 'Provider',
  'routing': {
    'balancers': [
      {
        'selector': ['auto-', 'auto-1'],
      },
      {
        'Selector': ['backup'],
      },
    ],
  },
  'outbounds': nodes,
};

void main() {
  test('only selected members are copies in a mixed Xray record', () {
    final standalone = [
      for (var i = 0; i < 184; i++) _node('Region $i', i % 4),
    ];
    final members = [for (var i = 0; i < 4; i++) _node('auto-$i', i)];
    for (final nodes in [
      [...members, ...standalone],
      [...standalone, ...members],
    ]) {
      final body = jsonEncode(_mixed(nodes));
      expect(() => parseSubscription(body), throwsFormatException);
      final result = parseSubscription(body, fullXray: true);
      expect(
        result.profiles.map((p) => p.name),
        standalone.map((n) => n['tag']),
      );
      expect(result.profiles.map((p) => p.id).toSet(), hasLength(184));
      expect(result.profiles.map((p) => p.sni).toSet(), hasLength(4));
    }
  });

  test('selectors match raw tag prefixes across all balancers', () {
    final body = jsonEncode(
      _mixed([
        _node('backup', 0),
        _node('auto-1', 0),
        _node('Auto-2', 0),
        _node('another-auto-3', 0),
        _node(' auto-4', 0),
        _node('backup-2', 1),
        _node('auto-5', 1),
      ]),
    );
    final result = parseSubscription(body, fullXray: true);
    expect(result.profiles.map((p) => p.name), [
      'Auto-2',
      'another-auto-3',
      'auto-4',
      'backup-2',
    ]);
  });

  test('unselected aliases still count toward the profile limit', () {
    final body = jsonEncode(
      _mixed([
        _node('auto-0', 0),
        for (var i = 0; i < 501; i++) _node('Region $i', 0),
      ]),
    );
    expect(
      () => parseSubscription(body, fullXray: true),
      throwsFormatException,
    );
  });
}
