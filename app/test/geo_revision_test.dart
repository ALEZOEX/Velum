import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_dataset.dart';

const standard = GeoRevision.standard;
const updated = GeoRevision.updated;
const ru = 'geoip:ru';
const ads = 'geosite:category-ads';
const game = 'geosite:steam';

class _Inventory {
  final installed = {
    standard: {ru, ads},
    updated: <String>{},
  };
  final requests = <Map<String, Map<String, dynamic>?>>[];
  String? failure, wrongVersion, wrongDigest;
  String state = 'disconnected';
  Completer<void>? barrier;
  final waiting = Completer<void>();

  Future<Map<String, dynamic>> call(
    String path,
    Map<String, dynamic>? body,
  ) async {
    requests.add({path: body});
    if (path == 'status' || path == 'connect') return {'state': state};
    final active =
        path == 'geodata?revision=${updated.version}' ||
            body?['revision'] == updated.version
        ? updated
        : standard;
    final id = body?['id'];
    final files = installed[active]!;
    if (id != null) {
      if (id == failure) return {'error': 'download'};
      files.add(id as String);
    }
    if (active == updated && barrier != null) {
      waiting.complete();
      await barrier!.future;
    }
    Map<String, dynamic> entry(String id) {
      final version = active == updated && id == wrongVersion
          ? standard.version
          : active.version;
      final digest = sha256.convert([1, 2, 3]).toString();
      return {
        'id': id,
        'count': 2,
        'size': 3,
        'sha256': digest,
        'version': version,
        'installed': files.contains(id),
        if (files.contains(id)) ...{
          'installedVersion': version,
          'installedSha256': active == updated && id == wrongDigest
              ? '0' * 64
              : digest,
        },
      };
    }

    return {
      'entries': [entry(ru), entry(ads), entry(game)],
    };
  }
}

void main() {
  late Directory path;
  late VelumClient client;
  late _Inventory api;

  VelumClient create({bool desktop = false}) {
    final c = desktop
        ? VelumClient(directory: path, daemonRequest: api.call)
        : VelumClient.android(directory: path, request: api.call);
    addTearDown(c.dispose);
    return c..state = 'disconnected';
  }

  setUp(() async {
    path = await Directory.systemTemp.createTemp('velum-geo-revision-');
    addTearDown(() => path.delete(recursive: true));
    api = _Inventory();
    client = create();
  });

  Future<void> prepare() =>
      client.prepareGeoRevision(current: () => true, progress: (_) {});
  Future<void> apply() =>
      client.activateGeoRevision(client.preparedGeo!, current: () => true);

  test(
    'two steps migrate installed IDs only, persist and revert on demand',
    () async {
      await client.refreshRouteCatalog();
      final before = client.datasets;
      await prepare();
      expect(client.datasets, same(before));
      expect(client.settings, isNot(contains('geoRevision')));
      expect(api.requests.skip(2), [
        {
          'geodata': {'revision': updated.version},
        },
        {
          'geodata': {'revision': updated.version, 'id': ru},
        },
        {
          'geodata': {'revision': updated.version, 'id': ads},
        },
      ]);
      await apply();
      expect(client.geoRevision, updated);
      expect(client.preparedGeo, isNull);
      expect(
        client.datasets.every((row) => row.version == updated.version),
        isTrue,
      );
      client = create();
      await client.initialize();
      expect(client.geoRevision, updated);
      await client.refreshRouteCatalog();
      expect(api.requests.last, {
        'geodata': {'revision': updated.version},
      });
      await client.importGeoFile(
        client.datasets.last,
        Uint8List.fromList([1, 2, 3]),
      );
      expect(api.requests.last, {
        'geodata/import': {
          'id': game,
          'revision': updated.version,
          'data': 'AQID',
        },
      });
      await prepare();
      expect(api.requests.last, {
        'geodata': {'id': game},
      });
      await apply();
      expect(client.settings, isNot(contains('geoRevision')));
      expect(client.routeCatalog['geosite'], {'steam', 'category-ads'});
      expect(
        await File('${path.path}/profiles.json').readAsString(),
        isNot(contains('geoRevision')),
      );
    },
  );

  test(
    'desktop checks every row before sending a revision-specific POST',
    () async {
      client = create(desktop: true);
      await client.refreshRouteCatalog();
      api.wrongVersion = game;
      await expectLater(prepare(), throwsFormatException);
      expect(api.requests.last, {'geodata?revision=${updated.version}': null});
      expect(client.preparedGeo, isNull);
      api.wrongVersion = null;
      await prepare();
      expect(api.requests.last, {
        'geodata': {'revision': updated.version, 'id': ads},
      });
      expect(client.geoRevision, standard);
    },
  );

  test('partial install, mixed digest, lost files and changed source stay inactive', () async {
    await client.refreshRouteCatalog();
    final before = client.datasets;
    api.failure = ads;
    await expectLater(prepare(), throwsFormatException);
    expect(api.installed[updated], {ru});
    expect(client.preparedGeo, isNull);
    api.failure = null;
    api.wrongDigest = ru;
    await expectLater(prepare(), throwsFormatException);
    api.wrongDigest = null;
    await prepare();
    api.installed[updated]!.remove(ru);
    await expectLater(apply(), throwsFormatException);
    await prepare();
    api.installed[standard]!.add(game);
    await expectLater(apply(), throwsFormatException);
    expect(client.datasets, same(before));
    expect(client.geoRevision, standard);
    expect(path.listSync(), isEmpty);
  });

  test(
    'offline, active tunnel, status race and cancelled approval cannot commit',
    () async {
      await client.refreshRouteCatalog();
      await prepare();
      for (final state in ['offline', 'error', 'running', 'reconnecting']) {
        client.state = state;
        await expectLater(apply(), throwsFormatException);
      }
      client.state = 'disconnected';
      api.state = 'running';
      await expectLater(apply(), throwsFormatException);
      api.state = 'disconnected';
      await prepare();
      api.barrier = Completer<void>();
      final pending = apply();
      await api.waiting.future;
      await client.refreshRouteCatalog();
      api.barrier!.complete();
      await expectLater(pending, throwsFormatException);
      expect(client.geoRevision, standard);
      expect(path.listSync(), isEmpty);
    },
  );

  test(
    'backup, ordinary settings, and auto checks never choose a revision',
    () async {
      final backup = jsonDecode(client.exportBackup());
      for (final version in [null, 'latest', 'f' * 40, 4, '']) {
        backup['settings']['geoRevision'] = version;
        await expectLater(
          client.restoreBackup(jsonEncode(backup)),
          throwsFormatException,
        );
      }
      backup['settings']['geoRevision'] = updated.version;
      await client.restoreBackup(jsonEncode(backup));
      await expectLater(
        client.saveSettings({'geoRevision': updated.version}),
        throwsFormatException,
      );
      await client.saveSettings({'geoAutoUpdate': true});
      await client.checkGeoUpdates();
      expect(client.geoRevision, standard);
      expect(api.requests, [
        {'geodata': null},
      ]);
      await prepare();
      await apply();
      expect(client.exportBackup(), isNot(contains('geoRevision')));
      backup['settings'].remove('geoRevision');
      await client.restoreBackup(jsonEncode(backup));
      expect(client.geoRevision, updated);
      api.wrongVersion = ads;
      await expectLater(client.refreshRouteCatalog(), throwsFormatException);
      expect(client.datasets, isEmpty);
    },
  );

  test(
    'only opt-in adds geoRevision to connections and preserves rules',
    () async {
      client.profiles.add(
        const Profile(
          'vless://00000000-0000-4000-8000-000000000001@host.invalid:443',
          'Local',
          id: 'one',
        ),
      );
      await client.saveSettings({
        'routeMode': 'rules',
        'rules': [
          {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
        ],
      });
      Future<Map> connect() async {
        await client.reconnect();
        return api.requests.lastWhere(
              (req) => req.containsKey('connect'),
            )['connect']!['settings']
            as Map;
      }

      final before = await connect();
      expect(before, isNot(contains('geoRevision')));
      await prepare();
      await apply();
      expect(await connect(), {...before, 'geoRevision': updated.version});
    },
  );

  test(
    'cancelled callback and failed persistence cannot replace live data',
    () async {
      await client.refreshRouteCatalog();
      final before = client.datasets;
      await prepare();
      var current = true;
      api.barrier = Completer<void>();
      final pending = client.activateGeoRevision(
        client.preparedGeo!,
        current: () => current,
      );
      await api.waiting.future;
      current = false;
      api.barrier!.complete();
      await expectLater(pending, throwsFormatException);
      expect(client.datasets, same(before));
      expect(client.geoRevision, standard);
      expect(path.listSync(), isEmpty);
      api.barrier = null;
      await prepare();
      // Force the atomic rename to fail in this isolated test directory.
      await Directory('${path.path}/profiles.json').create();
      await expectLater(apply(), throwsFormatException);
      expect(client.geoRevision, standard);
      expect(client.datasets, same(before));
      expect(client.busy, isFalse);
      expect(path.listSync(), hasLength(1));
    },
  );

  testWidgets(
    'switch requires separate consent including bypass and ads warning',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(home: RouteCatalogPage(client: client)),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String text) async {
        final finder = find.text(text);
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap('Подготовить обновление');
      expect(api.installed[updated], isEmpty);
      await tap('Подготовить');
      expect(client.geoRevision, standard);
      expect(api.installed[updated], {ru, ads});
      await tap('Выбрать «${updated.label}»');
      expect(find.textContaining('geoip:ru'), findsOneWidget);
      expect(find.textContaining('в обход VPN'), findsOneWidget);
      expect(find.textContaining('рекламных'), findsOneWidget);
      await tap('Отмена');
      expect(client.geoRevision, standard);
    },
  );
}
