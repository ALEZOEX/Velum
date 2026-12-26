import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';

const _bom = '\uFEFF';

Map<String, Object> _node(int i) => {
  'tag': 'Узел $i',
  'protocol': 'vless',
  'settings': {
    'address': '192.0.2.1',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'security': 'tls',
    'network': 'tcp',
    'tlsSettings': {'serverName': 'edge$i.invalid'},
  },
};

String _encoded(String input) =>
    RegExp('.{1,76}')
        .allMatches(base64.encode(utf8.encode(input)))
        .map((match) => match[0])
        .join('\r\n');

void main() {
  final nodes = List.generate(188, _node);
  final first = '$_bom${jsonEncode(nodes.take(2).toList())}';
  const separator = '\r\n \t\r\n$_bom\r\n';

  test('Each Xray document may start with a BOM after a line break', () {
    final feed = [
      first,
      jsonEncode(nodes[2]),
      jsonEncode(nodes.skip(3).toList()),
    ].join(separator);
    final reference = parseSubscription(jsonEncode(nodes), subscriptionId: 's');
    for (final body in [feed, _encoded(feed)]) {
      final result = parseSubscription(body, subscriptionId: 's');
      expect(result.received, 188);
      expect(
        result.profiles.map((p) => p.id),
        reference.profiles.map((p) => p.id),
      );
      expect(result.profiles.map((p) => p.sni), [
        for (var i = 0; i < 188; i++) 'edge$i.invalid',
      ]);
    }
  });

  test('A BOM cannot hide an invalid tail or replace a line break', () {
    final next = jsonEncode(nodes[2]);
    for (final tail in [
      '$_bom$next',
      '$separator[',
      '$separator[]',
      '$separator$next\r\n$_bom{"outbounds":[]}',
      '$separator${next.replaceFirst('{', '{"tag":"duplicate",')}',
    ]) {
      final feed = '$first$tail';
      for (final body in [feed, _encoded(feed)]) {
        expect(() => parseSubscription(body), throwsFormatException);
      }
    }
  });
}
