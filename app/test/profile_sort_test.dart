import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

class _CountedProfile extends Profile {
  _CountedProfile(int i)
    : super(
        '${i.isEven ? 'vless' : 'trojan'}://test@node$i.invalid:443',
        'Node ${i % 31}',
        favorite: i % 5 != 0,
      );

  int reads = 0;

  @override
  String get protocol {
    reads++;
    return super.protocol;
  }
}

void main() {
  for (final size in [188, 500]) {
    test('protocol sort reads each visible key once among $size profiles', () {
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );
      addTearDown(client.dispose);
      final rows = List.generate(size, _CountedProfile.new);
      client.profiles.addAll(rows);
      final expected = rows.where((p) => p.favorite).toList()
        ..sort(
          (a, b) =>
              '${a.protocol} ${a.name}'.compareTo('${b.protocol} ${b.name}'),
        );
      for (final row in rows) {
        row.reads = 0;
      }

      final sorted = client.filteredProfiles(
        sort: 'protocol',
        favoritesOnly: true,
      );
      expect(sorted, orderedEquals(expected));
      expect(client.profiles, orderedEquals(rows));
      expect(rows.fold<int>(0, (n, p) => n + p.reads), expected.length);
      expect(rows.where((p) => !p.favorite).every((p) => p.reads == 0), isTrue);
    });
  }
}
