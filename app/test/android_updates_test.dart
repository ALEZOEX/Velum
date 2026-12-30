import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_release.dart';
import 'package:velum/android_update_http.dart';
import 'package:velum/android_update_platform.dart';
import 'package:velum/android_updates.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_updates.dart';

const _installed = '0.1.0-alpha.6-preview.5';
const _next = '0.1.0-alpha.6';
const _abi = 'x86_64';

String _catalog([int n = 6, int? preview]) {
  final suffix = preview == null ? 'alpha.$n' : 'alpha.$n-preview.$preview';
  final name = 'velum-android-$_abi-$suffix.apk';
  final prefix = preview == null ? 'v' : 'android-v';
  final tag = '${prefix}0.1.0-$suffix';
  final digest = 'a' * 64;
  return jsonEncode([
    {
      'tag_name': tag,
      'draft': false,
      'prerelease': true,
      'assets': [
        {
          'name': name,
          'state': 'uploaded',
          'size': 3,
          'digest': 'sha256:$digest',
          'browser_download_url':
              'https://github.com/ALEZOEX/Velum/releases/download/$tag/$name',
        },
      ],
    },
  ]);
}

class _Platform extends AndroidUpdatePlatform {
  _Platform(this.dir);
  final Directory dir;
  DateTime now = DateTime.utc(2026, 12, 27);
  int checkedAt = 0;
  bool supported = true;
  bool trusted = true;
  bool freeNetwork = false;
  bool allowed = false;
  int permits = 0;
  int verified = 0;
  int installations = 0;
  String version = _installed;
  String? suppressed;
  AndroidRelease? available;
  UpdateMode preference = UpdateMode.manual;
  Completer<void>? gate;
  VoidCallback? onMarkChecked;

  @override
  Future<AndroidBuild?> info() async {
    await gate?.future;
    if (!supported) return null;
    return AndroidBuild(
      version: version,
      abi: _abi,
      directory: dir,
      mode: preference,
      checkedAt: checkedAt,
      canInstall: allowed,
      available: available,
      suppressed: suppressed,
    );
  }

  @override
  Future<void> mode(UpdateMode value) async => preference = value;
  @override
  Future<void> markChecked(AndroidRelease? value) async {
    onMarkChecked?.call();
    checkedAt = now.millisecondsSinceEpoch;
    available = value;
  }

  @override
  Future<void> suppress(String version) async => suppressed = version;
  @override
  Future<void> permission() async => permits++;
  @override
  Future<bool> unmetered() async => freeNetwork;
  @override
  Future<void> verify(AndroidRelease release) async {
    verified++;
    if (!trusted) throw const FormatException('sensitive-error');
  }

  @override
  Future<void> install(AndroidRelease release) async => installations++;
}

class _Http extends AndroidUpdateHttp {
  int requests = 0;
  int downloads = 0;
  String data = _catalog();
  final started = Completer<void>();
  Completer<void>? block;
  @override
  Future<String> releases() async {
    requests++;
    return data;
  }

  @override
  Future<void> download({
    required Uri url,
    required String sha256,
    required int size,
    required Directory directory,
    required void Function(int received) onProgress,
    required Future<bool> Function() canContinue,
  }) async {
    downloads++;
    expect(size, 3);
    expect(sha256, 'a' * 64);
    expect(url.host, 'github.com');
    if (!await canContinue()) throw const FormatException();
    final part = File.fromUri(directory.uri.resolve('candidate.part'));
    await part.writeAsBytes([1, 2, 3]);
    onProgress(1);
    if (!started.isCompleted) started.complete();
    await block?.future;
    if (!await canContinue()) throw const FormatException('sensitive-error');
    await part.rename(directory.uri.resolve('candidate.apk').toFilePath());
    onProgress(3);
  }
}

void main() {
  late Directory dir;
  late _Platform os;
  late _Http http;
  late AndroidUpdates updates;
  late int offers;
  AndroidUpdates create() => AndroidUpdates(
    platform: os,
    http: http,
    clock: () => os.now,
    onOffer: () => offers++,
  );
  Future<void> relaunch() async {
    updates.dispose();
    updates = create();
    await updates.resume();
  }

  Future<void> manual() async {
    await updates.resume(openPage: true);
    await updates.check();
    expect(updates.release?.version, _next);
  }

  File file(String name) => File.fromUri(dir.uri.resolve(name));
  setUp(() {
    dir = Directory.systemTemp.createTempSync('velum-apk-test-');
    os = _Platform(dir);
    http = _Http();
    offers = 0;
    updates = create();
  });
  tearDown(() {
    updates.dispose();
    dir.deleteSync(recursive: true);
  });

  test(
    'manual startup, settings and unsupported installations stay offline',
    () async {
      await updates.resume();
      await updates.resume(openPage: true);
      expect(updates.mode, UpdateMode.manual);
      expect(updates.build!.version, _installed);
      os.supported = false;
      await updates.resume();
      await updates.check();
      expect(updates.unavailable, isTrue);
      expect(http.requests, 0);
      expect(offers, 0);
    },
  );

  test(
    'opt-in notifies once and does not check on each foreground resume',
    () async {
      await updates.resume();
      await updates.changeMode(UpdateMode.notify);
      expect(offers, 1);
      expect(http.requests, 1);
      await updates.resume();
      await updates.resume(openPage: true);
      expect(http.requests, 1);
      expect(offers, 1);
      os.now = os.now.add(const Duration(days: 1));
      http.data = _catalog(7);
      await updates.resume();
      expect(offers, 2);
      expect(http.requests, 2);
      expect(http.downloads, 0);
      await updates.changeMode(UpdateMode.manual);
      os.now = os.now.add(const Duration(days: 2));
      await updates.resume();
      expect(http.requests, 2);
    },
  );

  test('cancel a check only before saving the result', () async {
    await updates.resume(openPage: true);
    updates.addListener(updates.cancel);
    await updates.check();
    expect(updates.note, 'Проверка отменена');
    expect(http.requests, 0);
    expect(os.checkedAt, 0);
    updates.removeListener(updates.cancel);

    os.onMarkChecked = updates.cancel;
    await updates.check();
    expect(updates.note, isNull);
    expect(updates.release?.version, _next);
    expect(os.available, same(updates.release));
  });

  test('preview checks, persists and revalidates the next split without installing', () async {
    os.version = '$_next-preview.11';
    http.data = _catalog(6, 12);
    await updates.resume(openPage: true);
    expect(http.requests, 0);
    await updates.check();
    expect(updates.release?.version, '$_next-preview.12');
    expect(http.downloads, 0);
    os.freeNetwork = true;
    await updates.changeMode(UpdateMode.unmetered);
    expect(updates.ready, isTrue);
    expect(http.downloads, 1);
    expect(os.verified, 1);
    await relaunch();
    expect(updates.ready, isTrue);
    expect(os.verified, 2);
    expect(
      updates.release?.url.pathSegments.last,
      'velum-android-$_abi-alpha.6-preview.12.apk',
    );
    expect(http.requests, 1);
    expect(http.downloads, 1);
    expect(os.installations, 0);
    expect(os.permits, 0);
  });

  test('unmetered restart uses the last offer without installing', () async {
    os.preference = UpdateMode.unmetered;
    await updates.resume();
    expect(http.requests, 1);
    expect(http.downloads, 0);
    os.freeNetwork = true;
    await relaunch();
    expect(http.requests, 1);
    expect(http.downloads, 1);
    expect(updates.ready, isTrue);
    expect(updates.received, 3);
    expect(file('candidate.json').readAsStringSync(), isNot(contains('https')));
    expect(os.installations, 0);
    expect(os.permits, 0);
    await updates.discard();
    expect(dir.listSync(), isEmpty);
    await relaunch();
    expect(updates.ready, isFalse);
    expect(http.downloads, 1, reason: 'discard must persist');
    os.now = os.now.add(const Duration(days: 1));
    http.data = _catalog(7);
    await updates.resume();
    expect(http.downloads, 2);
    expect(updates.release!.version, '0.1.0-alpha.7');
  });

  for (final cause in ['cancel', 'pause', 'metered']) {
    test('overlap, $cause and cleanup during an unattended transfer', () async {
      os.preference = UpdateMode.unmetered;
      os.freeNetwork = true;
      http.block = Completer<void>();
      final action = updates.resume();
      await http.started.future;
      expect(updates.received, 1);
      await updates.download();
      await updates.check();
      await updates.resume();
      expect(http.downloads, 1);
      expect(http.requests, 1);
      switch (cause) {
        case 'cancel':
          updates.cancel();
        case 'pause':
          updates.pause();
        default:
          os.freeNetwork = false;
      }
      http.block!.complete();
      await action;
      expect(updates.ready, isFalse);
      expect(updates.busy, isFalse);
      expect(os.verified, 0);
      expect(os.installations, 0);
      expect(dir.listSync(), isEmpty);
      if (cause == 'cancel') {
        expect(os.suppressed, _next);
        expect(updates.error, isNull);
        await relaunch();
        expect(http.downloads, 1);
        await updates.download();
        expect(http.downloads, 2);
        expect(updates.ready, isTrue);
      } else {
        expect(os.suppressed, isNull);
      }
    });
  }

  test(
    'incomplete preview allows retry without marking today as checked',
    () async {
      os.version = '$_next-preview.11';
      os.preference = UpdateMode.unmetered;
      os.freeNetwork = true;
      final catalog = jsonDecode(_catalog(6, 12)) as List;
      catalog.single['assets'].single['digest'] = null;
      http.data = jsonEncode(catalog);

      await updates.resume();
      expect(updates.error, contains('APK'));
      expect(updates.note, isNull);
      expect(os.checkedAt, 0);
      expect(offers, 0);
      expect(http.downloads, 0);
      await updates.resume();
      expect(http.requests, 1);

      // Repairing the release does not require waiting until tomorrow.
      http.data = _catalog(6, 12);
      await updates.check();
      expect(http.requests, 2);
      expect(updates.error, isNull);
      expect(updates.release?.version, '$_next-preview.12');
      expect(os.checkedAt, os.now.millisecondsSinceEpoch);
    },
  );

  test(
    'an incomplete newer release preserves a verified offline APK',
    () async {
      await manual();
      await updates.download();
      expect(updates.ready, isTrue);
      final checked = os.checkedAt;
      os.now = os.now.add(const Duration(days: 1));
      final entries = jsonDecode(_catalog(7)) as List;
      entries.single['assets'].single['state'] = 'starter';
      http.data = jsonEncode(entries);
      await updates.check();
      expect(updates.error, contains('APK'));
      expect(os.checkedAt, checked);
      expect(updates.ready, isTrue);
      expect(updates.release?.version, _next);
      expect(updates.newer, isNull);
      expect(os.available?.version, _next);
      expect(http.downloads, 1);
    },
  );

  test(
    'a full catalog containing this preview does not trigger retries',
    () async {
      os.preference = UpdateMode.notify;
      final entries = jsonDecode(_catalog(6, 5)) as List;
      entries.addAll(
        List.generate(
          androidReleasePageSize - 1,
          (i) => {
            'tag_name': 'linux-v0.1.0-alpha.6-preview.$i',
            'draft': false,
            'prerelease': true,
            'assets': [],
          },
        ),
      );
      http.data = jsonEncode(entries);
      await updates.resume();
      expect(updates.error, isNull);
      expect(updates.note, contains('списке'));
      expect(os.checkedAt, os.now.millisecondsSinceEpoch);
      os.now = os.now.add(const Duration(minutes: 16));
      await updates.resume();
      expect(http.requests, 1);
      expect(offers, 0);
    },
  );

  test('a crowded unrelated catalog preserves the verified update', () async {
    await manual();
    await updates.download();
    final checked = os.checkedAt;
    os.now = os.now.add(const Duration(days: 1));
    http.data = jsonEncode(
      List.generate(
        androidReleasePageSize,
        (i) => {
          'tag_name': 'linux-v0.1.0-alpha.6-preview.$i',
          'draft': false,
          'prerelease': true,
          'assets': [],
        },
      ),
    );
    await updates.check();
    expect(updates.error, contains('$androidReleasePageSize'));
    expect(os.checkedAt, checked);
    expect(os.available?.version, _next);
    expect(updates.ready, isTrue);
    expect(updates.release?.version, _next);
    expect(file('candidate.apk').readAsBytesSync(), [1, 2, 3]);
    expect(http.downloads, 1);
  });

  test('malformed catalogs do not count as a successful daily check', () async {
    os.preference = UpdateMode.notify;
    http.data = '<invalid catalog>';
    await updates.resume();
    expect(os.checkedAt, 0);
    expect(updates.error, isNotNull);
    await updates.resume();
    expect(http.requests, 1);
    http.data = _catalog();
    os.now = os.now.add(const Duration(minutes: 16));
    await updates.resume();
    expect(http.requests, 2);
    expect(os.checkedAt, os.now.millisecondsSinceEpoch);
    expect(offers, 1);
  });

  test(
    'failed native verification rejects bad signature and redacts details',
    () async {
      await manual();
      os.trusted = false;
      await updates.download();
      expect(updates.ready, isFalse);
      expect(updates.error, isNot(contains('sensitive-error')));
      expect(updates.error, contains('проверку'));
      expect(dir.listSync(), isEmpty);
      await updates.install(disconnected: () => true);
      expect(os.installations, 0);
    },
  );

  test(
    'checked packages can install only after permission and disconnect',
    () async {
      await manual();
      await updates.download();
      await updates.install(disconnected: () => true);
      expect(os.installations, 0);
      await updates.permission();
      expect(os.permits, 1);
      os.allowed = true;
      await updates.resume();
      await updates.install(disconnected: () => false);
      var first = true;
      await updates.install(
        disconnected: () {
          final result = first;
          first = false;
          return result;
        },
      );
      expect(os.installations, 0);
      await updates.install(disconnected: () => true);
      expect(os.installations, 1);
      os.version = _next;
      os.available = null;
      await relaunch();
      await updates.resume(openPage: true);
      expect(updates.ready, isFalse);
      expect(dir.listSync(), isEmpty);
    },
  );

  test(
    'opening settings during startup cannot miss an already saved APK',
    () async {
      await manual();
      await updates.download();
      updates.dispose();
      updates = create();
      os.gate = Completer<void>();
      final starting = updates.resume();
      await updates.resume(openPage: true);
      os.gate!.complete();
      await starting;
      expect(updates.ready, isTrue);
      expect(http.requests, 1);
      expect(os.verified, 2);
    },
  );

  test(
    'cached APK cannot hide newer versions and survives a recheck',
    () async {
      await manual();
      await updates.download();
      http.data = _catalog(7);
      await updates.check();
      expect(updates.ready, isTrue);
      expect(updates.newer?.version, '0.1.0-alpha.7');
      expect(updates.release!.version, _next);
      expect(http.downloads, 1);
      await updates.download();
      expect(http.downloads, 2);
      expect(updates.ready, isTrue);
      expect(updates.newer, isNull);
      expect(updates.release!.version, '0.1.0-alpha.7');
    },
  );

  test(
    'torn metadata, size mismatch and changed signer are discarded offline',
    () async {
      for (final defect in ['meta', 'size', 'signature']) {
        os.trusted = true;
        await manual();
        await updates.download();
        if (defect == 'meta') file('candidate.json').writeAsStringSync('bad');
        if (defect == 'size') file('candidate.apk').writeAsStringSync('x');
        os.trusted = defect != 'signature';
        await relaunch();
        await updates.resume(openPage: true);
        expect(updates.ready, isFalse);
        expect(updates.error, contains('проверку'));
        expect(dir.listSync(), isEmpty);
      }
      expect(http.requests, 3);
    },
  );

  test('partial discard clears install readiness', () async {
    os.allowed = true;
    await manual();
    await updates.download();
    expect(updates.ready, isTrue);
    Directory(file('candidate.tmp').path).createSync();
    await updates.discard();
    expect(file('candidate.apk').existsSync(), isFalse);
    expect(updates.error, isNotNull);
    expect(updates.ready, isFalse);
    await updates.install(disconnected: () => true);
    expect(os.installations, 0);
  });

  test('cache never follows an APK symlink', () async {
    await manual();
    final unrelated = file('unrelated')..writeAsStringSync('unchanged');
    Link(file('candidate.apk').path).createSync(unrelated.path);
    await updates.download();
    expect(updates.ready, isFalse);
    expect(updates.error, isNotNull);
    expect(http.downloads, 0);
    expect(unrelated.readAsStringSync(), 'unchanged');
  }, skip: Platform.isWindows);

  testWidgets('download offer stays separate from VPN and install consent', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = VelumClient.android(
      directory: dir,
      request: (_, _) => fail('App updates must not control the VPN'),
    )..state = 'running';
    addTearDown(client.dispose);
    os
      ..preference = UpdateMode.unmetered
      ..freeNetwork = true
      ..allowed = true;
    await tester.runAsync(() => updates.resume());
    expect(offers, 1);
    expect(http.downloads, 1);
    expect(os.installations, 0);
    // Keep the page in the background while mounting, then revalidate the
    // real temporary cache outside the widget test's simulated clock.
    updates.pause();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MobileUpdateEntry(client: client, updates: updates),
        ),
      ),
    );
    await tester.tap(find.text('Скачана версия $_next'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => updates.resume());
    await tester.pumpAndSettle();
    expect(find.text('Готово к установке'), findsOneWidget);
    expect(find.textContaining('тестовые версии (preview)'), findsOneWidget);
    expect(find.text('Перед установкой отключите VPN.'), findsOneWidget);
    final install = find.widgetWithText(FilledButton, 'Установить');
    expect(tester.widget<FilledButton>(install).enabled, isFalse);
    expect(os.installations, 0);
    expect(http.requests, 1);
    expect(http.downloads, 1);
    client.state = 'disconnected';
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(install);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(os.installations, 0);
    expect(updates.ready, isTrue);
    await tester.tap(install);
    await tester.pumpAndSettle();
    client.state = 'connecting';
    client.notifyListeners();
    await tester.tap(find.text('Продолжить'));
    await tester.pumpAndSettle();
    expect(os.installations, 0);
    client.state = 'disconnected';
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(install);
    await tester.pumpAndSettle();
    // A replacement with the same version still needs fresh consent.
    final changed = {...updates.release!.metadata, 'sha256': 'b' * 64};
    file('candidate.json').writeAsStringSync(jsonEncode(changed));
    updates.pause();
    await tester.runAsync(() => updates.resume());
    await tester.pumpAndSettle();
    expect(updates.release!.sha256, 'b' * 64);
    await tester.tap(find.text('Продолжить'));
    await tester.pumpAndSettle();
    expect(os.installations, 0);
    await tester.tap(install);
    await tester.pumpAndSettle();
    updates.pause();
    await tester.runAsync(() => updates.resume());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Продолжить'));
    await tester.pumpAndSettle();
    expect(os.installations, 1);
    expect(find.text('Подтвердите установку в Android'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings entry works with large text on a compact phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = VelumClient.android(
      directory: dir,
      request: (_, _) => fail('Unexpected Android call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    os.supported = false;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: MobileUpdateEntry(client: client, updates: updates),
        ),
      ),
    );
    await tester.tap(find.text('Обновление Velum'));
    await tester.pumpAndSettle();
    expect(find.text('Для этой сборки обновление недоступно'), findsOneWidget);
    expect(http.requests, 0);
    expect(tester.takeException(), isNull);
  });
}
