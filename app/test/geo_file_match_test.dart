import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/geo_file_match.dart';
import 'package:velum/route_dataset.dart';

void main() {
  final bytes = Uint8List.fromList([1, 2, 3]);
  final digest = sha256.convert(bytes).toString();
  final row = {
    'id': 'geosite:example',
    'size': bytes.length,
    'count': 1,
    'sha256': digest,
    'version': 'a' * 40,
    'installed': false,
  };

  List<RouteDataset> catalog([Map<String, Object> changes = const {}]) =>
      RouteDataset.parse({
        'entries': [
          {...row, ...changes},
        ],
      });

  test('matches the original row among 45 files of equal size', () async {
    final entries = RouteDataset.parse({
      'entries': [
        for (var i = 0; i < 45; i++)
          {
            ...row,
            'id': 'geoip:test$i',
            'sha256': i == 30 ? digest.toUpperCase() : '0' * 64,
          },
      ],
    });
    expect(await matchGeoFile(entries, bytes), same(entries[30]));
  });

  test('requires both the exact size and the current digest', () async {
    for (final entries in [
      <RouteDataset>[],
      catalog({'size': bytes.length + 1}),
      catalog({
        'installed': true,
        'installedVersion': 'b' * 40,
        'installedSha256': digest,
        'sha256': '0' * 64,
        'updateAvailable': true,
      }),
    ]) {
      await expectLater(matchGeoFile(entries, bytes), throwsFormatException);
    }
    await expectLater(
      matchGeoFile(catalog(), Uint8List(bytes.length)),
      throwsFormatException,
    );
  });

  test('an installed row cannot resolve a duplicate digest', () async {
    final entries = RouteDataset.parse({
      'entries': [
        row,
        {...row, 'id': 'geoip:other', 'installed': true},
      ],
    });
    await expectLater(
      matchGeoFile(entries, bytes),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('нескольким'),
        ),
      ),
    );
  });

  test(
    'rejects installed and blocked rows, allows repair and update',
    () async {
      for (final entries in [
        catalog({'installed': true}),
        catalog({'localError': 'invalid'}),
        catalog({'localError': 'cache'}),
      ]) {
        await expectLater(matchGeoFile(entries, bytes), throwsFormatException);
      }
      for (final entries in [
        catalog({'localError': 'integrity'}),
        catalog({
          'installed': true,
          'installedVersion': 'b' * 40,
          'installedSha256': '0' * 64,
          'updateAvailable': true,
        }),
      ]) {
        expect(await matchGeoFile(entries, bytes), same(entries.single));
      }
    },
  );

  test('hashes a snapshot of a maximum-size file in an isolate', () async {
    final large = Uint8List(2 * 1024 * 1024);
    final entries = catalog({
      'size': large.length,
      'sha256': sha256.convert(large).toString(),
    });
    final result = matchGeoFile(entries, large);
    large[0] = 1;
    expect(await result, same(entries.single));
    await expectLater(matchGeoFile(entries, large), throwsFormatException);
  });

  Uint8List pack(List<Object> files) =>
      utf8.encode(' \n\t${jsonEncode(['velum-geo-v1', ...files])}');

  List<RouteDataset> rows(List<String> files) => RouteDataset.parse({
    'entries': [
      for (final (i, file) in files.indexed)
        {
          ...row,
          'id': 'geoip:test$i',
          'size': utf8.encode(file).length,
          'sha256': sha256.convert(utf8.encode(file)).toString(),
          'installed': i == 0,
        },
    ],
  });

  test('matches raw bytes and reports an existing installation', () async {
    final entries = catalog({'installed': true});
    final file = (await matchGeoFiles(entries, bytes)).single;
    expect(file.entry, same(entries.single));
    expect(file.bytes, bytes);
    expect(file.bytes, isNot(same(bytes)));
  });

  test(
    'preserves exact UTF-8 bytes, order and identity across isolates',
    () async {
      const first = '{"name":"тест 𝄞","path":"a\\\\b"}\r\n';
      final second = ' ' * 33000 + '{}\n';
      final entries = rows([first, second]);
      final data = pack([second, first]);
      final pending = matchGeoFiles(entries, data);
      data.fillRange(0, data.length, 0);
      final files = await pending;
      expect(files, hasLength(2));
      expect(files.first.entry, same(entries.last));
      expect(files.first.bytes, utf8.encode(second));
      expect(files.last.entry, same(entries.first));
      expect(files.last.bytes, utf8.encode(first));
      expect(files.last.entry.installed, isTrue);
    },
  );

  test(
    'rejects the whole pack for any bad, duplicate or blocked item',
    () async {
      final entries = rows(['a', 'b']);
      for (final data in [
        pack([]),
        pack(['a', 'a']),
        pack(['a', 'z']),
        pack(['a', 2]),
        pack([
          'a',
          ['b'],
        ]),
        pack(['a', 'b', 'c']),
        utf8.encode('["velum-geo-v2","a"]'),
        utf8.encode('["velum-geo-v1","a",]'),
        Uint8List(2 * 1024 * 1024 + 1),
      ]) {
        await expectLater(matchGeoFiles(entries, data), throwsFormatException);
      }
      await expectLater(
        matchGeoFiles([
          ...entries,
          ...catalog({'localError': 'cache'}),
        ], pack(['a', String.fromCharCodes(bytes)])),
        throwsFormatException,
      );
      await expectLater(
        matchGeoFile(entries, pack(['b'])),
        throwsFormatException,
      );
    },
  );

  test('refuses malformed encodings instead of substituting U+FFFD', () async {
    final entries = rows(['\uFFFD']);
    for (final data in [
      utf8.encode(r'["velum-geo-v1","\ud800"]'),
      Uint8List.fromList([...utf8.encode('["velum-geo-v1","'), 255, 34, 93]),
    ]) {
      await expectLater(matchGeoFiles(entries, data), throwsFormatException);
    }
  });

  test('accepts 64 unique files and rejects 65', () async {
    final texts = List.generate(65, (i) => '{"i":$i}');
    final entries = rows(texts);
    expect(
      await matchGeoFiles(entries, pack(texts.sublist(0, 64))),
      hasLength(64),
    );
    await expectLater(
      matchGeoFiles(entries, pack(texts)),
      throwsFormatException,
    );
  });
}
