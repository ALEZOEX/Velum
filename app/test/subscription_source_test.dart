import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_source.dart';

void main() {
  test('adds format before the fragment and preserves the original URI', () {
    for (final suffix in ['', '?', '#format=links', '?#']) {
      final source = Uri.parse('https://example.test:9443/a%2Fb$suffix');
      final original = source.toString();
      expect(
        xraySubscriptionSource(source).toString(),
        'https://example.test:9443/a%2Fb?format=xray'
        '${source.hasFragment ? '#${source.fragment}' : ''}',
      );
      expect(source.toString(), original);
    }
  });

  test('preserves repeated keys, bare flags, escaping and nested links', () {
    const prefix = 'https://[::1]:8443/p?tag=a+b&flag&tag=a%20b&';
    const tail =
        '&url=https%3A%2F%2Fexample.test%3Fformat%3Dlinks%26a%3Db'
        '&token=a%2Bb%2F==#end';
    final source = Uri.parse('${prefix}format=links$tail');
    final result = xraySubscriptionSource(source);
    expect(result.toString(), '${prefix}format=xray$tail');
    expect(xraySubscriptionSource(result), same(result));
  });

  test('appends after duplicate and empty fields', () {
    final source = Uri.parse('https://example.test/?a&a=2&');
    expect(xraySubscriptionSource(source).query, 'a&a=2&&format=xray');
  });

  test('rejects unsafe and ambiguous sources without exposing input', () {
    for (final input in [
      'http://example.test/private',
      'https:///private',
      'https://secret@example.test/private',
      for (final query in [
        'format=xray&format=xray',
        'format=xray&format=links',
        'format=other',
        'format',
        'format=',
        'FORMAT=xray',
        'format%5B%5D=links',
        '%2566ormat=links',
        '%FF=links',
        'format=%2578ray',
        'key=1;format=links',
      ])
        'https://example.test/private?$query',
    ]) {
      expect(
        () => xraySubscriptionSource(Uri.parse(input)),
        throwsA(
          isA<FormatException>().having(
            (error) => error.toString(),
            'message',
            'FormatException: Invalid subscription source',
          ),
        ),
        reason: input,
      );
    }
  });
}
