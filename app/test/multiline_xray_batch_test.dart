import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_parse.dart';

const _pretty = JsonEncoder.withIndent('  ');

Map<String, Object> _group(String name) => {
  'remarks': name,
  'outbounds': [
    for (final tag in ['North', 'South'])
      {
        'tag': tag,
        'protocol': 'vless',
        'settings': {
          'address': '192.0.2.1',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {
          'network': 'tcp',
          'security': 'tls',
          'tlsSettings': {'serverName': 'edge.invalid'},
        },
      },
  ],
};

void main() {
  String padded(String text) {
    final bytes = utf8.encode(text);
    return base64.encode([...bytes, if (bytes.length % 3 == 0) 32]);
  }

  test(
    'two separately encoded Xray lists share grouping and identity',
    () async {
      final groups = List.generate(94, (i) => _group('Provider $i'));
      final first = padded(jsonEncode(groups.take(1).toList()));
      final second = padded(_pretty.convert(groups.skip(1).toList()));
      final value = '$first\r\n\r\n$second';
      final flat = parseSubscription(jsonEncode(groups), subscriptionId: 'url');
      final preview = await parseFetchedSubscription(
        value,
        'url',
        preview: true,
      );
      final manual = parseSubscription(value, subscriptionId: 'url');
      expect(preview.counts, (withSni: 188, tcp: 188, xhttp: 0));
      for (final result in [preview.parsed, manual]) {
        expect(result.format, SubscriptionFormat.encodedXray);
        expect(result.received, 188);
        expect(
          result.profiles.map((p) => p.id),
          flat.profiles.map((p) => p.id),
        );
        expect(result.profiles.last.name, 'Provider 93 · South');
      }
    },
  );

  test('a broken or mixed section cannot supply half a JSON record', () {
    final group = jsonEncode(_group('Hidden'));
    for (final parts in [
      ['[', '$group]'],
      [group, '[]'],
      [group, 'socks5://example.invalid:1080'],
    ]) {
      expect(
        () => parseSubscription(parts.map(padded).join('\n')),
        throwsFormatException,
      );
    }
  });

  test('Two multiline provider arrays preserve all 188 named profiles', () {
    final groups = List.generate(94, (i) => _group('Provider $i'));
    final batch = [
      _pretty.convert(groups.take(47).toList()),
      _pretty.convert(groups.skip(47).toList()),
    ].join(' \t\r\n\r\n ');
    final flat = parseSubscription(jsonEncode(groups), subscriptionId: 'test');
    for (final encoded in [false, true]) {
      final result = parseSubscription(
        encoded ? base64.encode(utf8.encode(batch)) : batch,
        subscriptionId: 'test',
      );
      expect(result.received, 188);
      expect(result.profiles.map((p) => p.id).toSet(), hasLength(188));
      expect(result.profiles.map((p) => p.id), flat.profiles.map((p) => p.id));
      expect(result.profiles.last.name, 'Provider 93 · South');
      expect(
        result.format,
        encoded ? SubscriptionFormat.encodedXray : SubscriptionFormat.xray,
      );
    }
  });

  test('Escaped quotes, backslashes and brackets do not split documents', () {
    const name = r'A\"}][{\\';
    final batch =
        '${_pretty.convert(_group(name))}\n${jsonEncode([_group("B")])}';
    final result = parseSubscription(batch);
    expect(result.profiles.first.name, '$name · North');
    expect(result.profiles.last.name, 'B · South');
  });

  test('Reject the whole batch without leaking a later document', () {
    final first = _pretty.convert([_group('A')]);
    final second = _pretty.convert(_group('private-value'));
    for (final bad in [
      '$first$second',
      '$first  $second',
      '$first\n${second.substring(0, second.length - 1)}',
      '$first\n$second\nprivate-value',
      '$first\n$second\n[]',
      '$first\n$second\n{"version":1,"servers":[]}',
      '$first\n$second\nvless://private-value',
      '$first\n${second.replaceFirst('{', r'{"rem\u0061rks":"dup",')}',
      '$first\n${_pretty.convert(List.filled(maxProfiles, _group("private-value")))}',
      '$first\n${_pretty.convert(List.filled(maxProfiles ~/ 2, _group("private-value")))}',
    ]) {
      expect(
        () => parseSubscription(bad),
        throwsA(
          isA<FormatException>().having(
            (e) => e.toString(),
            'message',
            isNot(contains('private-value')),
          ),
        ),
      );
    }
  });
}
