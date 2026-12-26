import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_vpn.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_dataset.dart';

Map<String, dynamic> entry(bool installed) => {
  'id': 'geoip:sample',
  'count': 25473,
  'size': 732437,
  'sha256': 'a' * 64,
  'version': 'c' * 40,
  'installed': installed,
};
Map<String, dynamic> inventory(bool installed) => {
  'entries': [entry(installed)],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('malformed or duplicate metadata never grants access', () {
    for (final invalid in [
      {'id': 'geoip:../../file'},
      {'id': 'https://example.invalid'},
      {'id': 'geoip:UPPER'},
      {'id': 'geoip:${'x' * 33}'},
      {'count': 65537},
      {'size': 2 * 1024 * 1024 + 1},
      {'size': 0},
      {'sha256': 'x' * 64},
      {'version': 'c' * 39},
      {'installed': 'true'},
      {'updateAvailable': true},
      {'installedSha256': 'untrusted'},
      {'localError': 'cache'},
      {'localError': 'integrity'},
      {'localError': 'invalid'},
      {'installed': false, 'localError': '/private/path'},
    ]) {
      expect(
        () => RouteDataset.parse({
          'entries': [
            {...entry(true), ...invalid},
          ],
        }),
        throwsFormatException,
      );
    }
    expect(
      () => RouteDataset.parse({
        'entries': [entry(true), entry(false)],
      }),
      throwsFormatException,
    );
  });

  testWidgets(
    'a damaged dataset requires a confirmed repair, an unsafe path is left alone',
    (tester) async {
      final posts = <Object?>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          expect(method, 'geodata');
          if (body != null) posts.add(body);
          return {
            'entries': [
              {
                ...entry(posts.isNotEmpty),
                if (posts.isEmpty) 'localError': 'integrity',
              },
              {...entry(false), 'id': 'geoip:unsafe', 'localError': 'cache'},
              {
                ...entry(false),
                'id': 'geoip:unsupported',
                'localError': 'invalid',
              },
            ],
          };
        },
      );
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(home: RouteCatalogPage(client: client)),
      );
      await tester.pumpAndSettle();
      expect(client.routeCatalog['geoip'], isEmpty);
      expect(find.textContaining('контрольной суммы'), findsOneWidget);
      await tester.ensureVisible(find.text('Скачать заново'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Скачать заново'));
      await tester.pumpAndSettle();
      expect(posts, isEmpty);
      await tester.tap(find.text('Скачать'));
      await tester.pumpAndSettle();
      expect(client.routeCatalog['geoip'], {'sample'});
      expect(find.text('Установлен и проверен'), findsOneWidget);
      for (final id in ['unsafe', 'unsupported']) {
        await expectLater(
          client.refreshRouteCatalog(install: 'geoip:$id'),
          throwsFormatException,
        );
      }
      expect(posts, [
        {'id': 'geoip:sample'},
      ]);
    },
  );

  test('opt-in updates only verified previous revisions, retries after a day and keeps fallback', () async {
    final day = DateTime.utc(2026, 12, 12);
    final calls = <Map<String, dynamic>?>[];
    var failed = false;
    var current = false;
    final client = VelumClient(
      directory: Directory('unused'),
      daemonRequest: (method, body) async {
        expect(method, 'geodata');
        calls.add(body);
        if (body != null) {
          if (!failed) {
            failed = true;
            throw const FormatException('private upstream details');
          }
          current = true;
        }
        return {
          'entries': [
            {...entry(false), 'id': 'geoip:other'},
            {...entry(true), 'id': 'geosite:extra'},
            {
              ...entry(true),
              if (!current) ...{
                'installedVersion': 'b' * 40,
                'installedSha256': 'd' * 64,
                'updateAvailable': true,
              },
            },
          ],
        };
      },
    );
    addTearDown(client.dispose);
    await client.checkGeoUpdates(now: day);
    expect(calls, isEmpty);
    client.settings['geoAutoUpdate'] = true;
    final pending = client.checkGeoUpdates(now: day);
    await Future.wait([pending, client.checkGeoUpdates(now: day)]);
    expect(calls, [
      null,
      {'id': 'geoip:sample'},
      null,
    ]);
    expect(client.routeCatalog['geoip'], {'sample'});
    expect(client.geoUpdateError, isNotEmpty);
    expect(client.geoUpdateError, isNot(contains('private')));
    await client.checkGeoUpdates(now: day.add(const Duration(hours: 23)));
    expect(calls.length, 3);
    await client.checkGeoUpdates(now: day.add(const Duration(days: 1)));
    expect(calls.skip(3), [
      null,
      {'id': 'geoip:sample'},
    ]);
    expect(client.datasets.last.updateAvailable, isFalse);
    expect(client.geoUpdateError, isEmpty);
  });

  test('Android rechecks a previous revision after an update failure', () async {
    const channel = MethodChannel('app.velum/vpn');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <dynamic>[];
    var readable = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'directory') return Directory.systemTemp.path;
      expect(call.method, 'geodata');
      final body = jsonDecode(call.arguments);
      calls.add(body);
      if (body['id'] != null) return '{"error":"download"}';
      if (!readable) return '{"error":"cache"}';
      return jsonEncode({
        'entries': [
          {
            ...entry(true),
            'installedVersion': 'b' * 40,
            'installedSha256': 'd' * 64,
            'updateAvailable': true,
          },
        ],
      });
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final client = await createAndroidClient();
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();
    await expectLater(
      client.refreshRouteCatalog(install: 'geoip:sample'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'download failure',
          contains('Проверьте подключение'),
        ),
      ),
    );
    expect(client.routeCatalog['geoip'], {'sample'});
    expect(client.datasets.single.installedVersion, 'b' * 40);
    expect(client.datasets.single.updateAvailable, isTrue);
    expect(calls, [
      {},
      {'id': 'geoip:sample'},
      {},
    ]);
    readable = false;
    await expectLater(
      client.refreshRouteCatalog(install: 'geoip:sample'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'cache failure',
          DatasetIssue.cache.message,
        ),
      ),
    );
    expect(client.datasets, isEmpty);
    expect(client.routeCatalog['geoip'], isEmpty);
    expect(calls.length, 5);
  });

  test('Android discards a late recovery scan after a session change', () async {
    final scanStarted = Completer<void>();
    final delayed = Completer<Map<String, dynamic>>();
    var initial = true;
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        if (method == 'status') {
          return {'state': 'running', 'activeProfile': 'changed'};
        }
        expect(method, 'geodata');
        if (initial) {
          initial = false;
          return inventory(false);
        }
        if (body != null) return {'error': 'integrity'};
        scanStarted.complete();
        return delayed.future;
      },
    );
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();
    final pending = client.refreshRouteCatalog(install: 'geoip:sample');
    await scanStarted.future;
    await client.refresh();
    delayed.complete(inventory(true));
    await expectLater(pending, throwsFormatException);
    expect(client.datasets, isEmpty);
  });

  test('Android lists inventory, posts only known IDs and clears stale trust on failure', () async {
    const channel = MethodChannel('app.velum/vpn');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <dynamic>[];
    var malformed = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'directory') return Directory.systemTemp.path;
      expect(call.method, 'geodata');
      final body = jsonDecode(call.arguments);
      calls.add(body);
      if (malformed) return '{"entries":"do not echo"}';
      return jsonEncode(inventory(body['id'] != null));
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final client = await createAndroidClient();
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();
    expect(client.routeCatalog['geoip'], isEmpty);
    await expectLater(
      client.refreshRouteCatalog(install: 'geoip:other'),
      throwsFormatException,
    );
    await client.refreshRouteCatalog(install: 'geoip:sample');
    expect(client.routeCatalog['geoip'], {'sample'});
    expect(calls, [
      {},
      {'id': 'geoip:sample'},
    ]);
    malformed = true;
    await expectLater(
      client.refreshRouteCatalog(),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'safe message',
          isNot(contains('do not echo')),
        ),
      ),
    );
    expect(client.datasets, isEmpty);
  });

  test(
    'service change invalidates pending requests and installed IDs',
    () async {
      final delayed = Completer<Map<String, dynamic>>();
      var mode = 'console';
      var count = 0;
      final client = VelumClient(
        directory: Directory('unused'),
        daemonRequest: (method, body) async {
          if (method == 'status') {
            return {'state': 'disconnected', 'serviceMode': mode};
          }
          expect(method, 'geodata');
          expect(body, isNull);
          return ++count == 1 ? inventory(true) : delayed.future;
        },
      );
      addTearDown(client.dispose);
      await client.refresh();
      await client.refreshRouteCatalog();
      expect(client.routeCatalog['geoip'], {'sample'});
      final pending = client.refreshRouteCatalog();
      mode = 'systemd';
      await client.refresh();
      expect(client.datasets, isEmpty);
      delayed.complete(inventory(true));
      await expectLater(pending, throwsFormatException);
      expect(client.datasets, isEmpty);
    },
  );

  testWidgets(
    'opening editor discovers local data, download needs confirmation and returns to rule picker',
    (tester) async {
      var installed = false;
      final requests = <Map<String, dynamic>?>[];
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          expect(method, 'geodata');
          requests.add(body);
          if (body != null) installed = true;
          return inventory(installed);
        },
      );
      client.state = 'disconnected';
      addTearDown(client.dispose);
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      Future<void> open() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: arenaTheme(Brightness.dark),
            home: Scaffold(
              body: ArenaRouting(client: client, onBack: () {}),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await open();
      expect(requests, [null]);
      await tap(find.text('Геобазы'));
      await tap(find.text('Скачать'));
      expect(find.textContaining('raw.githubusercontent.com'), findsOneWidget);
      await tap(find.text('Отмена'));
      expect(requests.every((e) => e == null), isTrue);
      await tap(find.text('Скачать'));
      await tap(find.text('Скачать').last);
      expect(find.text('Установлен и проверен'), findsOneWidget);
      expect(requests.whereType<Map>(), [
        {'id': 'geoip:sample'},
      ]);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      requests.clear();
      await open();
      expect(requests, [null]);
      await tap(find.text('Добавить правило'));
      await tap(find.byType(DropdownButtonFormField<String>).first);
      await tap(find.text('GeoIP').last);
      await tap(find.byType(DropdownButtonFormField<String>).at(1));
      expect(find.text('sample'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
}
