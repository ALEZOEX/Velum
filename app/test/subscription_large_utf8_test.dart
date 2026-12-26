import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_parse.dart';

String _link(int i) => 'trojan://synthetic@node$i.invalid:443#Москва';

String _fold(String value) =>
    RegExp('.{1,76}').allMatches(value).map((m) => m[0]).join('\r\n');

void main() {
  for (final separator in ['\u0085', '\u2028', '\u2029']) {
    test('76-column fold after U+${separator.codeUnitAt(0).toRadixString(16)} '
        'keeps all 188 rows', () async {
      final rows = List.generate(188, _link);
      // A 76-column fold follows 57 decoded bytes, exactly after the break.
      rows[0] += 'x' * (57 - utf8.encode(rows.first + separator).length);
      final plain = rows.join(separator);
      expect(parseSubscription(plain).profiles.map((p) => p.uri), rows);
      for (final codec in [base64, base64Url]) {
        final body = _fold(codec.encode(utf8.encode(plain)));
        expect(parseSubscription(body).profiles.map((p) => p.uri), rows);
        final result = await parseFetchedSubscription(body, 'feed');
        expect(result.parsed.profiles.map((p) => p.uri), rows);
      }
    });
  }

  test('nonbreaking indentation cannot hide a URI at an ambiguous join', () {
    final first = _link(0);
    final aligned = first + 'x' * (-utf8.encode(first).length % 3);
    final tail = '\u00a0${List.generate(187, (i) => _link(i + 1)).join('\n')}';
    final body =
        '${base64.encode(utf8.encode(aligned))}\n'
        '${base64.encode(utf8.encode(tail))}';
    expect(() => parseSubscription(body), throwsFormatException);
  });

  test(
    'folds through UTF-8 and between padding signs keep both lists',
    () async {
      final rows = List.generate(188, _link);
      final head = rows.take(2).join('\n');
      rows[1] += 'x' * ((1 - utf8.encode(head).length) % 3);
      final prefix = base64.encode(utf8.encode(rows.take(2).join('\n')));
      expect(prefix, endsWith('=='));
      final tail = base64Url.encode(utf8.encode(rows.skip(2).join('\n')));
      expect(tail, matches(RegExp('[-_]')));
      final body =
          '${_fold(prefix.substring(0, prefix.length - 1))}\r\n=\r\n'
          '${_fold(tail.replaceAll('=', ''))}';
      final result = await parseFetchedSubscription(
        body,
        'feed',
        preview: true,
      );
      expect(result.parsed.received, 188);
      expect(result.parsed.profiles.map((p) => p.uri), rows);
    },
  );
}
