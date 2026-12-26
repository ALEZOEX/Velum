import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/models.dart';

const _id = '00000000-0000-4000-8000-000000000001';
const _bom = '\uFEFF';

String _sni(int i) => 'edge$i.invalid';

String _link(int i) {
  final prefix = i.isEven ? 'trojan://synthetic' : 'vless://$_id';
  return '$prefix@192.0.2.${1 + i % 2}:443?security=tls&sni=${_sni(i)}#Node';
}

Map<String, Object> _outbound(int i) => {
  'protocol': 'vless',
  'tag': 'Узел-$i',
  'settings': {'address': '192.0.2.1', 'port': 443, 'id': _id},
  'streamSettings': {
    'security': 'tls',
    'tlsSettings': {'serverName': _sni(i)},
    'network': i.isEven ? 'tcp' : 'xhttp',
    if (i.isOdd) 'xhttpSettings': {'path': '/stream'},
  },
};

String _fold(String encoded) =>
    RegExp('.{1,76}').allMatches(encoded).map((match) => match[0]).join('\r\n');

void main() {
  final links = List.generate(188, _link);
  final groups = [
    for (final offset in [0, 94])
      {'outbounds': List.generate(94, (i) => _outbound(offset + i))},
  ];

  for (final (format, encodedFormat, body) in [
    (
      SubscriptionFormat.links,
      SubscriptionFormat.encodedLinks,
      links.join('\n'),
    ),
    (
      SubscriptionFormat.xray,
      SubscriptionFormat.encodedXray,
      const JsonEncoder.withIndent('  ').convert(groups),
    ),
  ]) {
    test(
      'BOM, CRLF and folded Base64 preserve 188 profiles in ${format.name}',
      () {
        final clean = parseSubscription(body, subscriptionId: 'fixture');
        final text = '$_bom${body.replaceAll('\n', '\r\n')}\r\n';
        final bytes = utf8.encode(text);
        for (final (input, expected) in [
          (text, format),
          ('$_bom${_fold(base64.encode(bytes))}\r\n', encodedFormat),
          (_fold(base64Url.encode(bytes).replaceAll('=', '')), encodedFormat),
        ]) {
          final result = parseSubscription(input, subscriptionId: 'fixture');
          expect(result.format, expected);
          expect(result.received, 188);
          expect(result.profiles.map((p) => p.sni), List.generate(188, _sni));
          expect(result.profiles.map((p) => p.id).toSet(), hasLength(188));
          expect(
            result.profiles.map((p) => p.id),
            clean.profiles.map((p) => p.id),
          );
          expect(
            result.profiles.map((p) => p.uri),
            clean.profiles.map((p) => p.uri),
          );
        }
      },
    );
  }

  test('Malformed tails never import just the first two valid rows', () {
    final prefix = '$_bom${links.take(2).join('\r\n')}\r\n';
    for (final invalid in [
      '${prefix}broken\r\n${links.skip(3).join('\r\n')}',
      '$_bom${jsonEncode(groups)}\r\n{',
      '$_bom\r\n',
    ]) {
      expect(() => parseSubscription(invalid), throwsFormatException);
      expect(
        () => parseSubscription(_fold(base64.encode(utf8.encode(invalid)))),
        throwsFormatException,
      );
    }
    final encoded = base64.encode(utf8.encode(prefix));
    expect(
      () => parseSubscription('${_fold(encoded)}\r\n!'),
      throwsFormatException,
    );
    expect(
      () => parseSubscription(
        _fold(base64.encode([...utf8.encode(prefix), 0xff])),
      ),
      throwsFormatException,
    );
  });
}
