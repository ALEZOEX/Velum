import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_preset.dart';
import 'package:velum/route_rules.dart';

void main() {
  test(
    'list rules keep first occurrences after domain and CIDR normalization',
    () {
      for (final action in routeActions.keys) {
        final result = parseRouteList(
          ' .EXAMPLE.org \r\n192.0.2.0/24\nexample.ORG\n\n'
          '2001:0DB8:0::/32\r2001:db8::/32\napi.example.org',
          action,
        );
        expect(result.duplicates, 2);
        expect(result.rules, [
          {'type': 'domain', 'value': 'example.org', 'action': action},
          {'type': 'cidr', 'value': '192.0.2.0/24', 'action': action},
          {'type': 'cidr', 'value': '2001:db8::/32', 'action': action},
          {'type': 'domain', 'value': 'api.example.org', 'action': action},
        ]);
      }
    },
  );

  test('invalid rows fail the whole list without echoing the input', () {
    for (final bad in [
      'example.org,example.net',
      'example.org example.net',
      'https://private.example/path',
      '192.0.2.1/24',
      '2001:db8::1/127',
      '2001:db8::/129',
      '192.0.2.0/33',
      'bad..example',
    ]) {
      expect(
        () => parseRouteList('example.org\r\n\n$bad\nexample.net', 'direct'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(startsWith('Строка 3.'), isNot(contains(bad))),
          ),
        ),
      );
    }
    expect(() => parseRouteList('  \n', 'block'), throwsFormatException);
    expect(() => parseRouteList('a.example', 'typo'), throwsFormatException);
    expect(() => parseRouteList('x' * 1048577, 'proxy'), throwsFormatException);
  });

  test('rule budget counts unique entries and does not truncate', () {
    final input = List.generate(500, (i) => '$i.example').join('\n');
    expect(parseRouteList('$input\n0.EXAMPLE', 'proxy').rules, hasLength(500));
    expect(
      () => parseRouteList('$input\n500.example', 'proxy'),
      throwsFormatException,
    );
    final rows = parseRouteList(
      '0.0.0.0/0\n::/0\n192.0.2.128/25\n2001:db8::1/128',
      'direct',
    ).rules;
    expect(hasBroadDirect(rows), isTrue);
    expect(rows, hasLength(4));
  });
}
