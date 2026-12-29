import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_dataset.dart';
import 'package:velum/route_profiles.dart';

const standard = GeoRevision.standard;
const updated = GeoRevision.updated;
const ru = 'geoip:ru';
const ads = 'geosite:category-ads';
const game = 'geosite:steam';

Uint8List _contents(GeoRevision revision, String id) => id == game
    ? Uint8List.fromList([1, 2, 3])
    : utf8.encode(
        jsonEncode({
          'id': id,
          'version': revision.version,
          if (id == ads) 'padding': 'x' * 32769,
        }),
      );

Uint8List _pack(List<Uint8List> files) => utf8.encode(
  jsonEncode(['velum-geo-v1', for (final bytes in files) utf8.decode(bytes)]),
);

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
    if (path == 'forgetSource') return {'forgotten': true};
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
      final bytes = _contents(active, id);
      final digest = sha256.convert(bytes).toString();
      return {
        'id': id,
        'count': 2,
        'size': bytes.length,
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

  const localProfile = Profile(
    'vless://00000000-0000-4000-8000-000000000001@host.invalid:443',
    'Local',
    id: 'one',
  );
  const directSettings = {
    'routeMode': 'rules',
    'rules': [
      {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
    ],
  };

  test('desktop rejects a replacement daemon installing a different default even for identical bytes', () async {
    client = VelumClient(
      directory: path,
      daemonRequest: (method, body) async {
        final reply = await api.call(method, body);
        if (body != null) {
          for (final row in reply['entries'] as List) {
            row['version'] = 'b' * 40;
            if (row['installed'] == true) {
              row['installedVersion'] = row['version'];
            }
          }
        }
        return reply;
      },
    );
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();
    await expectLater(
      client.refreshRouteCatalog(install: game),
      throwsFormatException,
    );
    expect(client.datasets, isEmpty);
  });

  test(
    'inconsistent installed revision cannot authorize a direct rule',
    () async {
      var patch = <String, dynamic>{};
      client = VelumClient(
        directory: path,
        daemonRequest: (method, body) async {
          final reply = await api.call(method, body);
          if (method == 'geodata') {
            reply['entries'].first.addAll(patch);
          }
          return reply;
        },
      )..state = 'disconnected';
      addTearDown(client.dispose);
      client.profiles.add(localProfile);
      client.settings.addAll(directSettings);
      for (patch in [
        {'installedVersion': 'c' * 40},
        {'installedSha256': '0' * 64},
        {'installedVersion': updated.version, 'updateAvailable': true},
      ]) {
        await client.reconnect();
        expect(api.requests.any((r) => r.containsKey('connect')), isFalse);
        expect(client.datasets, isEmpty);
      }
    },
  );

  test('provider uses opted-in Geo only and stops if a service ignores the pin or loses the file', () async {
    await client.refreshRouteCatalog();
    await prepare();
    await apply();
    const policy = RouteProfile('Xray', 'rules', [
      {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
      {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
      {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
    ]);
    client.subscriptions.add(
      const Subscription(
        id: 'provider',
        url: 'https://provider.invalid',
        title: 'Provider',
        approvedRouting: policy,
      ),
    );
    client.profiles.add(
      const Profile(
        'vless://00000000-0000-4000-8000-000000000001@host.invalid:443',
        'Provider',
        id: 'one',
        subscriptionId: 'provider',
      ),
    );
    client.exclusions = 'private.invalid';
    await client.reconnect();
    final body = api.requests.last['connect']!;
    expect(body['settings']['geoRevision'], updated.version);
    expect(body['settings']['rules'], policy.rules);
    expect(body['exclusions'], isEmpty);
    api.requests.clear();
    api.wrongVersion = ru;
    await client.reconnect();
    expect(client.datasets, isEmpty);
    api.wrongVersion = null;
    api.installed[updated]!.remove(ru);
    await client.reconnect();
    expect(api.requests.any((r) => r.containsKey('connect')), isFalse);
    expect(client.geoRevision, updated);
  });

  for (final change in ['global', 'theme']) {
    test(
      'rechecks Geo routing after a pending catalog read and a $change edit',
      () async {
        client.profiles.add(localProfile);
        await client.saveSettings(directSettings);
        await prepare();
        await apply();
        api.barrier = Completer<void>();
        final connecting = client.reconnect();
        await api.waiting.future;
        await client.saveSettings(
          change == 'global' ? {'routeMode': 'global'} : {'theme': 'dark'},
        );
        api.barrier!.complete();
        await connecting;
        final connects = api.requests.map((r) => r['connect']).nonNulls;
        if (change == 'global') {
          expect(client.settings['routeMode'], 'global');
          expect(connects, isEmpty);
          expect(client.message, isNotEmpty);
        } else {
          expect(connects.single['settings']['rules'], directSettings['rules']);
        }
      },
    );
  }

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
        {
          'forgetSource': {'source': 'all'},
        },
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

  Future<int?> local(Uint8List bytes, {bool accept = true}) =>
      client.prepareGeoRevision(
        current: () => true,
        progress: (_) {},
        offline: (bytes: bytes, confirm: (_) async => accept),
      );

  test('offline preparation validates all bytes and supports separate packs in both directions', () async {
    await client.refreshRouteCatalog();
    final selected = client.datasets;
    final ip = _contents(updated, ru);
    final sites = _contents(updated, ads);
    final original = _contents(standard, ru);
    for (final bad in [
      original,
      _pack([ip, original]),
      _pack([ip, ip]),
      _contents(updated, game),
    ]) {
      await expectLater(local(bad), throwsFormatException);
    }
    expect(await local(_pack([ip, sites]), accept: false), isNull);
    expect(api.installed[updated], isEmpty);
    expect(await local(ip), 1);
    expect(client.preparedGeo, isNull);
    expect(await local(_pack([ip, sites])), 0);
    expect(client.datasets, same(selected));
    expect(client.geoRevision, standard);
    await apply();
    expect(client.geoRevision, updated);
    api.installed[standard]!.remove(ru);
    expect(await local(original), 0);
    expect(client.geoRevision, updated);
    await apply();
    expect(client.geoRevision, standard);
    expect(api.requests.where((r) => r['geodata']?['id'] != null), isEmpty);
    expect(api.requests.map((r) => r['geodata/import']).nonNulls, [
      {'id': ru, 'revision': updated.version, 'data': base64Encode(ip)},
      {'id': ads, 'revision': updated.version, 'data': base64Encode(sites)},
      {'id': ru, 'data': base64Encode(original)},
    ]);
  });

  test('offline confirmation cannot switch revision or install after catalog refresh', () async {
    await client.refreshRouteCatalog();
    await expectLater(
      client.prepareGeoRevision(
        current: () => true,
        progress: (_) {},
        offline: (
          bytes: _contents(updated, ru),
          confirm: (_) async {
            await client.refreshRouteCatalog();
            return true;
          },
        ),
      ),
      throwsFormatException,
    );
    expect(api.installed[updated], isEmpty);
    expect(client.preparedGeo, isNull);
  });

  testWidgets(
    'Android picker can pause the app and stages only after consent',
    (tester) async {
      api.installed[standard]!.remove(ads);
      const channel = MethodChannel('app.velum/vpn');
      final messenger = tester.binding.defaultBinaryMessenger;
      var picked = _contents(standard, ru);
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'pickGeo');
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        return picked;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(home: RouteCatalogPage(client: client)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byTooltip('Фильтр по состоянию').hitTestable(),
        findsOneWidget,
      );
      final button = find.text('Подготовить из файла');
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Файл не совпадает с выбранной версией'),
        findsOneWidget,
      );
      picked = _contents(updated, ru);
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Подготовить из файла?'), findsOneWidget);
      expect(api.installed[updated], isEmpty);
      await tester.tap(find.text('Подготовить'));
      await tester.pumpAndSettle();
      expect(find.text('Выбрать «${updated.label}»'), findsOneWidget);
      expect(client.geoRevision, standard);
      expect(api.installed[updated], {ru});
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
