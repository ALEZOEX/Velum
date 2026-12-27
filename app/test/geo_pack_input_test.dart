import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/geo_file_match.dart';
import 'package:velum/route_dataset.dart';

const _limit = 2 * 1024 * 1024;

Uint8List _pack(List<String> files) =>
    utf8.encode(jsonEncode(['velum-geo-v1', ...files]));

void main() {
  // Same wire format as geoexport and the Android importer. The last file
  // is already installed and must still be verified before skipping it.
  final files = [
    for (var i = 0; i < 12; i++)
      '{"version":2,"rules":[{"ip_cidr":["192.0.2.$i/32"]}]}\n',
    for (var i = 0; i < 35; i++)
      '{"version":2,"rules":[{"domain_suffix":["host$i.test"]}]}\n',
  ];
  const duplicate = '"version":1,';
  files.last = files.last.replaceFirst('{', '{${' ' * duplicate.length}');
  final catalog = RouteDataset.parse({
    'entries': [
      for (final (i, text) in files.indexed)
        {
          'id': '${i < 12 ? 'geoip' : 'geosite'}:test$i',
          'version': 'a' * 40,
          'size': utf8.encode(text).length,
          'sha256': sha256.convert(utf8.encode(text)).toString(),
          'count': 1,
          'installed': i == files.length - 1,
        },
    ],
  });

  test(
    'accepts 47 exact files at the bundle limit, rejects one more byte',
    () async {
      final encoded = _pack(files);
      final input = Uint8List(_limit + 1)
        ..setAll(0, encoded)
        ..fillRange(encoded.length, _limit + 1, 0x20);
      final result = await matchGeoFiles(
        catalog,
        Uint8List.sublistView(input, 0, _limit),
      );
      expect(result, hasLength(47));
      for (final (i, match) in result.indexed) {
        expect(match.entry, same(catalog[i]));
        expect(match.bytes, utf8.encode(files[i]));
      }
      await expectLater(matchGeoFiles(catalog, input), throwsFormatException);
    },
  );

  test('accepts the previous 45 files as a subset of 47', () async {
    final previous = files.take(45).toList();
    final result = await matchGeoFiles(catalog, _pack(previous));
    expect(result, hasLength(45));
    for (final (i, match) in result.indexed) {
      expect(match.entry, same(catalog[i]));
      expect(match.bytes, utf8.encode(previous[i]));
    }
  });

  test(
    'rejects same-size damage in the final installed file as a unit',
    () async {
      final shadowed = files.last.replaceFirst(
        ' ' * duplicate.length,
        duplicate,
      );
      expect(jsonDecode(shadowed), jsonDecode(files.last));
      for (final changed in [
        shadowed,
        files.last.replaceFirst('host34', 'host99'),
      ]) {
        expect(utf8.encode(changed).length, catalog.last.size);
        final data = _pack([...files.take(files.length - 1), changed]);
        await expectLater(matchGeoFiles(catalog, data), throwsFormatException);
      }
    },
  );

  test(
    'rejects extra metadata and deeply nested inputs without echoing them',
    () async {
      for (final data in [
        utf8.encode(
          jsonEncode([
            'velum-geo-v1',
            files.first,
            {'id': catalog.last.id, 'sha256': catalog.first.sha256},
          ]),
        ),
        utf8.encode('[' * (_limit ~/ 2) + ']' * (_limit ~/ 2)),
      ]) {
        await expectLater(
          matchGeoFiles(catalog, data),
          throwsA(
            isA<FormatException>().having((e) => e.source, 'source', isNull),
          ),
        );
      }
    },
  );
}
