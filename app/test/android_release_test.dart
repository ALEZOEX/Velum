import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_release.dart';

import '../tool/verify_android_release.dart' as verification;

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

Map<String, Object> previewRelease(String version) {
  final tag = 'android-v$version';
  final suffix = version.substring(version.indexOf('-') + 1);
  return {
    'tag_name': tag,
    'draft': false,
    'prerelease': true,
    'assets': [
      for (final abi in [arm, x64])
        {
          ...asset(version, abi),
          'name': 'velum-android-$abi-$suffix.apk',
          'browser_download_url': '$base$tag/velum-android-$abi-$suffix.apk',
        },
    ],
  };
}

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
  test('beta.1 reaches preview.12 and ordinary alpha.5 on both ABIs', () {
    const beta = '0.1.0-beta.1';
    const preview = '$next-preview.12';
    final catalog = [release(beta), previewRelease(preview)];
    for (final from in [preview, '0.1.0-alpha.5']) {
      verification.verifyCatalogVisibility(jsonEncode(catalog), from, beta);
      for (final abi in [arm, x64]) {
        final update = choose(catalog, installed: from, abi: abi)!;
        expect(
          update.url.toString(),
          '${base}v$beta/velum-android-$abi-beta.1.apk',
        );
        expect(
          AndroidRelease.cached(update.metadata, from, abi)?.version,
          beta,
        );
      }
    }
    expect(choose(catalog, installed: beta), isNull);
  });

  test(
    'release check catches a displaced ordinary update on legacy clients',
    () {
      const from = '0.1.0-alpha.4';
      const ordinary = '0.1.0-alpha.5';
      const preview = '$next-preview.12';
      final catalog = [
        previewRelease(preview),
        for (var i = 1; i <= 18; i++)
          {'tag_name': 'linux-v$next-preview.$i', 'draft': false},
        release(ordinary),
      ];
      verification.verifyCatalogVisibility(jsonEncode(catalog), from, ordinary);
      catalog.insert(1, {
        'tag_name': 'linux-v$next-preview.19',
        'draft': false,
      });
      expect(choose(catalog, installed: from)?.version, ordinary);
      verification.verifyCatalogVisibility(
        jsonEncode(catalog),
        '$next-preview.11',
        preview,
      );
      expect(
        () => verification.verifyCatalogVisibility(
          jsonEncode(catalog),
          from,
          ordinary,
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'release check requires both ABIs and the same winner in each window',
    () {
      const from = '0.1.0-alpha.4';
      const ordinary = '0.1.0-alpha.5';
      final partial = release(ordinary)..['assets'] = [asset(ordinary)];
      expect(
        () => verification.verifyCatalogVisibility(
          jsonEncode([partial]),
          from,
          ordinary,
        ),
        throwsA(isA<IncompleteAndroidRelease>()),
      );
      final catalog = [
        release(ordinary),
        for (var i = 1; i <= 19; i++)
          {'tag_name': 'linux-v$next-preview.$i', 'draft': false},
        release(next),
      ];
      expect(
        () => verification.verifyCatalogVisibility(
          jsonEncode(catalog),
          from,
          ordinary,
        ),
        throwsFormatException,
      );
    },
  );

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

  test('only preview installs receive public Android previews', () {
    const current = '$next-preview.9';
    const target = '$next-preview.10';
    final entries = [
      previewRelease(target),
      previewRelease('$next-preview.8'),
      release('0.1.0-alpha.5'),
    ];
    for (final abi in [arm, x64]) {
      final apk = choose(entries, installed: current, abi: abi)!;
      expect(apk.version, target);
      expect(apk.abi, abi);
      expect(
        apk.url.toString(),
        '${base}android-v$target/velum-android-$abi-alpha.6-preview.10.apk',
      );
      expect(isValidAndroidUpdateUrl(apk.url), isTrue);
      expect(AndroidRelease.cached(apk.metadata, current, abi)?.url, apk.url);
      expect(
        choose(entries, installed: '0.1.0-alpha.4', abi: abi)?.version,
        '0.1.0-alpha.5',
      );
      for (final from in [
        '0.1.0-alpha.5',
        '0.0.1-beta.1',
        '0.0.1',
        target,
        '$next-preview.11',
        '0.0.1-preview.1',
      ]) {
        expect(
          choose([entries.first], installed: from, abi: abi),
          isNull,
          reason: from,
        );
        expect(
          AndroidRelease.cached(apk.metadata, from, abi),
          isNull,
          reason: from,
        );
      }
    }
    expect(
      choose([...entries, release(next)], installed: current)?.version,
      next,
    );
    const later = '0.1.0-beta.1-preview.1';
    expect(
      choose([
        release(next),
        previewRelease(later),
      ], installed: target)?.version,
      later,
    );
    expect(choose([previewRelease(later)], installed: next), isNull);
  });

  test('rejects noncanonical preview tags, paths, drafts and duplicates', () {
    const current = '$next-preview.9';
    const target = '$next-preview.10';
    final good = previewRelease(target);
    final files = good['assets'] as List<Map<String, Object>>;
    final url = files.first['browser_download_url'] as String;
    for (final bad in [
      url.replaceFirst('android-v', 'v'),
      url.replaceFirst('android-v', 'linux-v'),
      url.replaceFirst('github.com', 'github.com.invalid'),
      url.replaceFirst('arm64-v8a', 'arm64'),
      url.replaceFirst('-alpha.6-preview.10.apk', '-preview.10.apk'),
      url.replaceFirst('preview.10/', 'preview.11/'),
      '$url?x',
      '$url#x',
    ]) {
      expect(isValidAndroidUpdateUrl(Uri.parse(bad)), isFalse, reason: bad);
      expect(
        choose([
          {
            ...good,
            'assets': [
              {...files.first, 'browser_download_url': bad},
            ],
          },
        ], installed: current),
        isNull,
      );
    }
    for (final invalid in [
      {...good, 'draft': true},
      {...good, 'prerelease': false},
      {...good, 'tag_name': 'v$target'},
      {...good, 'tag_name': 'android-v$next'},
      {
        ...good,
        'assets': [files.first, files.first],
      },
      {
        ...good,
        'assets': [files.last],
      },
      {
        ...good,
        'assets': [
          {...files.first, 'digest': null},
        ],
      },
      previewRelease('$next-preview.011'),
      previewRelease('1.0.0-preview.12'),
      previewRelease('$next-preview.1000000000'),
    ]) {
      expect(choose([invalid], installed: current), isNull);
    }
    expect(choose([good, good], installed: current), isNull);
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

  test('strict lookup distinguishes a broken Android split from no update', () {
    const current = '$next-preview.11';
    const target = '$next-preview.12';
    final good = previewRelease(target);
    final files = good['assets'] as List<Map<String, Object>>;
    AndroidRelease? lookup(
      List<Object> entries, {
      String installed = current,
    }) => newestAndroidRelease(
      jsonEncode(entries),
      installedVersion: installed,
      abi: arm,
      strict: true,
    );

    final incomplete = {
      ...good,
      'assets': [files.last],
    };
    for (final broken in [
      [incomplete],
      [
        {...good, 'assets': []},
      ],
      [good, good],
      [
        {
          ...good,
          'assets': [files.first, files.first],
        },
      ],
      [
        release(next)..['assets'] = [asset(next, x64)],
      ],
    ]) {
      expect(() => lookup(broken), throwsA(isA<IncompleteAndroidRelease>()));
    }
    final newer = {...previewRelease('$next-preview.13'), 'assets': []};
    expect(lookup([newer, good])?.version, target);
    expect(lookup([good, newer])?.version, target);
    expect(lookup([incomplete, release(next)])?.version, next);
    expect(lookup([release(next), incomplete])?.version, next);
    expect(lookup([incomplete], installed: '0.1.0-alpha.5'), isNull);
    expect(
      lookup([
        {...incomplete, 'draft': true},
      ]),
      isNull,
    );
    expect(lookup([release(next)..['assets'] = []]), isNull);
    expect(lookup([previewRelease(current)..['assets'] = []]), isNull);
    expect(choose([incomplete], installed: current), isNull);
  });

  test('invalid input fails closed', () {
    for (final body in ['{', '{}', 'null', '[null, {}, false]']) {
      expect(
        newestAndroidRelease(body, installedVersion: next, abi: arm),
        isNull,
      );
    }
  });
}
