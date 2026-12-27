import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_release.dart';

const arm = 'arm64-v8a';
const x64 = 'x86_64';
const base = 'https://github.com/ALEZOEX/Velum/releases/download/';
final hash = 'Af' * 32;

Map<String, Object> asset(String version, [String abi = arm]) {
  final name = 'velum-android-$abi-${version.split('-').last}.apk';
  return {
    'name': name,
    'browser_download_url': '${base}v$version/$name',
    'digest': 'sha256:$hash',
    'size': 160 * 1024 * 1024,
    'state': 'uploaded',
  };
}

Map<String, Object> release(String version) => {
  'draft': false,
  'prerelease': version.contains('-'),
  'tag_name': 'v$version',
  'assets': [asset(version), asset(version, x64)],
};

AndroidRelease? choose(
  List<Object> entries, {
  String installed = '0.1.0-alpha.5',
  String abi = arm,
}) => newestAndroidRelease(
  jsonEncode(entries),
  installedVersion: installed,
  abi: abi,
);

void main() {
  const next = '0.1.0-alpha.6';
  test(
    'selects by numeric version and exact ABI across unordered releases',
    () {
      final entries = [
        release('0.1.0-alpha.10'),
        release('0.1.0-alpha.11')..['draft'] = true,
        release('0.1.0-alpha.12-preview.3'),
        release('0.1.0-dev'),
        release('0.1.0-alpha.9'),
      ];
      final apk = choose(entries, abi: x64)!;
      expect(apk.version, '0.1.0-alpha.10');
      expect(apk.abi, x64);
      expect(apk.size, 160 * 1024 * 1024);
      expect(apk.sha256, hash.toLowerCase());
      expect(
        apk.url.toString(),
        '${base}v0.1.0-alpha.10/velum-android-x86_64-alpha.10.apk',
      );
      expect(isValidAndroidUpdateUrl(apk.url), isTrue);
      expect(choose(entries, abi: 'x86'), isNull);
    },
  );

  test('public Android previews stay out of automatic updates', () {
    const preview = '$next-preview.6';
    const tag = 'android-v$preview';
    final catalog = jsonEncode([
      {
        'tag_name': tag,
        'prerelease': true,
        'draft': false,
        'assets': [
          for (final abi in [arm, x64])
            {
              ...asset(next, abi),
              'name': 'velum-android-$abi-alpha.6-preview.6.apk',
              'browser_download_url':
                  '$base$tag/velum-android-$abi-alpha.6-preview.6.apk',
            },
        ],
      },
      release('0.1.0-alpha.5'),
    ]);
    for (final abi in [arm, x64]) {
      AndroidRelease? update(String from) => newestAndroidRelease(
        catalog,
        installedVersion: from,
        abi: abi,
        strict: true,
      );
      expect(update('0.1.0-alpha.4')?.version, '0.1.0-alpha.5');
      expect(update('0.1.0-alpha.5'), isNull);
      expect(update(preview), isNull);
    }
  });

  test('preview can advance to its numbered release, never downgrade', () {
    final entries = [release(next)];
    expect(choose(entries, installed: '$next-preview.5')?.version, next);
    for (final installed in [next, '0.1.0-alpha.7-preview.1', 'invalid']) {
      expect(choose(entries, installed: installed), isNull);
    }
  });

  test('stable excludes prereleases and beta follows alpha', () {
    final entries = [
      release('1.10.0-beta.1'),
      release('1.9.0'),
      release('1.10.0-alpha.99'),
    ];
    expect(choose(entries, installed: '1.8.0')?.version, '1.9.0');
    expect(choose(entries)?.version, '1.10.0-beta.1');
    expect(
      choose([release('1.10.0')], installed: '1.10.0-beta.1')?.version,
      '1.10.0',
    );
    expect(choose([release(next)..['prerelease'] = false]), isNull);
  });

  test(
    'requires a single canonical uploaded APK with bounded size and digest',
    () {
      final url = asset(next)['browser_download_url'] as String;
      for (final change in <Map<String, Object?>>[
        {'size': 0},
        {'size': 160 * 1024 * 1024 + 1},
        {'size': 1.5},
        {'digest': null},
        {'digest': 'sha256:${hash}a'},
        {'digest': 'sha256:${"g" * 64}'},
        {'state': 'new'},
        {'name': 'other.apk'},
        for (final bad in [
          url.replaceFirst('github.com', 'github.com.evil'),
          '$url?q',
          '$url#',
          url.replaceFirst('v0.', 'v1.'),
          url.replaceFirst('https:', 'http:'),
        ])
          {'browser_download_url': bad},
      ]) {
        final apk = <String, Object?>{...asset(next), ...change};
        expect(
          choose([
            release(next)..['assets'] = [apk],
          ]),
          isNull,
          reason: '$change',
        );
      }
      expect(
        choose([
          release(next)..['assets'] = [asset(next), asset(next)],
        ]),
        isNull,
      );
      expect(choose([release(next), release(next)]), isNull);
      expect(
        choose([
          release(next)..['assets'] = [asset(next, x64)],
        ]),
        isNull,
      );
      expect(isValidAndroidUpdateUrl(Uri.parse('$url?x')), isFalse);
    },
  );

  test('invalid input fails closed', () {
    for (final body in ['{', '{}', 'null', '[null, {}, false]']) {
      expect(
        newestAndroidRelease(body, installedVersion: next, abi: arm),
        isNull,
      );
    }
  });
}
