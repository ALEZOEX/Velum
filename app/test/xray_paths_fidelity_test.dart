import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

String _path(int i) =>
    '/edge/%2f%252F+東京𠮷/$i?x=+%20&host=other.invalid&sni=other.invalid#%23+$i';

Map<String, Object> _node(int i, {String? path, String? host}) => {
  'tag': 'Edge #${i % 2}',
  'protocol': 'vless',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'network': 'xhttp',
    'security': 'tls',
    'tlsSettings': {'serverName': 'Front$i.invalid'},
    'xhttpSettings': {
      'path': path ?? _path(i),
      'host': host ?? 'cdn$i.invalid:8443',
    },
  },
};

void main() {
  test('Group labels leave nested XHTTP queries intact for all 188 nodes', () {
    final feed = jsonEncode([
      for (var i = 0; i < 188; i += 2)
        {
          'remarks': 'Group $i',
          'outbounds': [_node(i), _node(i + 1)],
        },
    ]);
    final profiles = parseSubscription(feed).profiles;
    expect(profiles, hasLength(188));
    for (final (i, profile) in profiles.indexed) {
      expect(profile.name, 'Group ${i - i % 2} · Edge #${i % 2}');
      expect(profile.server, '192.0.2.1');
      expect(profile.sni, 'Front$i.invalid');
      expect(Uri.parse(profile.uri).queryParametersAll, {
        'type': ['xhttp'],
        'security': ['tls'],
        'encryption': ['none'],
        'sni': [profile.sni],
        'host': ['cdn$i.invalid:8443'],
        'path': [_path(i)],
      });
    }
  });

  test(
    'Rejects XHTTP values that would silently change during UTF-8 encoding',
    () {
      for (final node in [
        _node(1, path: '/edge/%2F+\ud800?x=1#test'),
        _node(1, host: 'cdn\udfff.invalid'),
      ]) {
        final feed = jsonEncode([_node(0), node]);
        expect(() => parseSubscription(feed), throwsFormatException);
      }
    },
  );
}
