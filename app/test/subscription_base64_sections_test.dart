import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_parse.dart';

String _link(int i) =>
    'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?'
    'security=tls&sni=edge$i.invalid&type=${i < 2 ? 'tcp' : 'xhttp'}#Node$i';

String _encode(String value) => base64.encode(utf8.encode(value));

String _fold(String value) =>
    RegExp('.{1,76}').allMatches(value).map((m) => m[0]).join('\r\n');

void main() {
  final links = List.generate(188, _link);
  final prefix = links.take(2).join('\n');
  final aligned = prefix.padRight((prefix.length + 2) ~/ 3 * 3);
  final padded = _encode('$aligned ');
  final tail = _encode(links.skip(2).join('\n'));

  test(
    'HTTPS preview and import keep both independently padded lists',
    () async {
      for (final separator in ['\n', '\r\n \t\r\n']) {
        final body = '${_fold(padded)}$separator${_fold(tail)}';
        final result = await parseFetchedSubscription(
          body,
          'feed',
          preview: true,
        );
        expect(result.counts, (withSni: 188, tcp: 2, xhttp: 186));
        expect(result.parsed.format, SubscriptionFormat.encodedLinks);
        expect(result.parsed.received, 188);
        expect(result.parsed.profiles.map((p) => p.uri), links);
        final manual = parseSubscription(body);
        expect(manual.received, 188);
        expect(manual.profiles.map((p) => p.uri), links);
        final saved = await parseFetchedSubscription(body, 'feed');
        expect(saved.parsed.profiles.map((p) => p.uri), links);
      }
    },
  );

  test('ambiguous unpadded join must not hide a node inside a label', () async {
    final first = _encode(aligned.replaceAll(' ', 'x'));
    for (final lead in ['', '  ', '\uFEFF']) {
      final second = _encode('$lead${links.skip(2).join('\n')}');
      await expectLater(
        parseFetchedSubscription('$first\n\n$second', 'feed'),
        throwsFormatException,
      );
    }
  });

  test(
    'ordinary whitespace folds and decoded line breaks remain valid',
    () async {
      for (final body in [
        _fold(_encode(links.join('\n'))).replaceAll('\r\n', '\n\n'),
        '${_encode('$aligned\n')}\n$tail',
        '${_encode('$aligned\n  ')}\n$tail',
        _encode('$prefix\n\n${links.skip(2).join('\n')}'),
      ]) {
        final result = await parseFetchedSubscription(body, 'feed');
        expect(result.parsed.profiles.map((p) => p.uri), links);
      }
    },
  );

  test('duplicates and row diagnostics span all sections', () async {
    final result = await parseFetchedSubscription(
      '$padded\n$padded\n$tail',
      'feed',
    );
    expect(result.parsed.received, 190);
    expect(result.parsed.profiles.map((p) => p.uri), links);
    final bad = _encode('${links.last}\nbad');
    await expectLater(
      parseFetchedSubscription('$padded\n$bad', 'feed'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('Некорректная запись 4 из 4'),
        ),
      ),
    );
  });

  test(
    'corrupt, empty and oversized sections abort the entire response',
    () async {
      for (final suffix in [
        '!',
        base64.encode([255]),
        _encode('# only a comment'),
        _encode('\n'),
        _encode('${links.last}\nbad'),
        _encode(List.filled(maxProfiles - 1, links.first).join('\n')),
        ' ' * maxImportBytes,
      ]) {
        await expectLater(
          parseFetchedSubscription('$padded\n$suffix', 'feed'),
          throwsA(
            isA<FormatException>().having((e) => e.source, 'source', isNull),
          ),
        );
      }
    },
  );
}
