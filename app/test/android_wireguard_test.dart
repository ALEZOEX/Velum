import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_vpn.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_probes.dart';
import 'package:velum/mobile_qr_import.dart';
import 'package:velum/wireguard.dart';

const config = '''[Interface]
PrivateKey=synthetic-secret
Address=10.77.0.2
DNS=10.77.0.1
[Peer]
PublicKey=synthetic-public
Endpoint=[2001:db8::1]:51820
AllowedIPs=10.77.0.0/24
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const vpn = MethodChannel('app.velum/vpn');
  const apps = MethodChannel('app.velum/apps');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <String>[];
  late Directory directory;
  late VelumClient client;
  late Map<String, dynamic> status;
  late String source;
  late Future<String?> Function() pick;
  late String Function() validate;
  late Future<String> Function(List<String>) forget;
  late String? scope;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('velum-android-wg-');
    status = {'state': 'disconnected'};
    source = config;
    pick = () async => source;
    validate = () => '{"endpoint":"[2001:db8::1]:51820"}';
    forget = (_) async => throw StateError('unexpected cleanup');
    scope = 'all';
    messenger.setMockMethodCallHandler(apps, (call) async {
      calls.add(call.method);
      expect(call.method, 'mode');
      expect(call.arguments, isNull);
      if (scope == null) {
        throw PlatformException(code: 'unavailable', message: config);
      }
      return scope;
    });
    messenger.setMockMethodCallHandler(vpn, (call) async {
      calls.add(call.method);
      if (call.method == 'directory') return directory.path;
      if (call.method == 'pickWireGuard') {
        expect(call.arguments, isNull);
        return pick();
      }
      final body = jsonDecode(call.arguments as String) as Map<String, dynamic>;
      switch (call.method) {
        case 'wireguard':
          expect(body.keys, ['config']);
          expect(body['config'] == source, isTrue);
          return validate();
        case 'forgetSource':
          expect(body, {'source': 'all'});
          return '{"forgotten":true}';
        case 'forgetWireGuard':
          expect(body.keys, ['fingerprints']);
          return forget(List<String>.from(body['fingerprints'] as List));
        case 'connect':
          final profile = client.profiles.singleWhere(
            (p) => p.uri == body['uri'],
          );
          expect(body['settings']['mode'], 'tun');
          expect(body['settings']['ipv6'], isTrue);
          expect(body['exclusions'], isEmpty);
          status = {
            'state': 'running',
            'mode': 'tun',
            'activeProfile': profile.fingerprint,
          };
          return jsonEncode(status);
        case 'status':
          return jsonEncode(status);
        default:
          throw MissingPluginException();
      }
    });
  });

  // Create the connection queue in the zone driving this test. A future
  // created by setUp runs outside the fake clock used by widget taps.
  Future<void> prepareClient() async {
    client = await createAndroidClient();
    client.state = 'disconnected';
    calls.clear();
  }

  tearDown(() {
    client.dispose();
    messenger.setMockMethodCallHandler(vpn, null);
    messenger.setMockMethodCallHandler(apps, null);
    directory.deleteSync(recursive: true);
  });

  Future<bool> importFile() => client.importWireGuardFile(current: () => true);

  test('rejected directives preserve the selected WireGuard profile', () async {
    await prepareClient();
    await importFile();
    source = 'PostUp = synthetic-command\n$config';
    validate = () => throw PlatformException(code: 'invalid', message: source);
    final previous = client.profiles.single;
    final selected = client.selected;
    final file = File('${directory.path}/profiles.json');
    final before = file.readAsStringSync();
    await expectLater(
      importFile(),
      throwsA(
        isA<FormatException>()
            .having((error) => error.source, 'source', isNull)
            .having(
              (error) => error.message,
              'message',
              isNot(contains('synthetic')),
            ),
      ),
    );
    expect(client.profiles.single == previous, isTrue);
    expect(client.selected, selected);
    expect(file.readAsStringSync() == before, isTrue);
  });

  test('dismissal while queued discards an already validated file', () async {
    await prepareClient();
    await importFile();
    final started = Completer<void>();
    final done = Completer<String>();
    forget = (_) {
      started.complete();
      return done.future;
    };
    final removal = client.remove(0);
    await started.future;
    source = config.replaceFirst('synthetic-secret', 'synthetic-replacement');
    var validated = false;
    validate = () {
      validated = true;
      return '{"endpoint":"[2001:db8::1]:51820"}';
    };
    var open = true;
    final pending = client.importWireGuardFile(
      current: () {
        // Dismiss after validation and before the queued writes can resume.
        if (validated && open) {
          validated = false;
          scheduleMicrotask(() {
            open = false;
            done.complete('{"forgotten":true}');
          });
        }
        return open;
      },
    );
    await removal;
    expect(await pending, isFalse);
    expect(client.profiles, isEmpty);
    final file = File('${directory.path}/profiles.json');
    expect(jsonDecode(await file.readAsString())['profiles'], isEmpty);
  });

  test('dismissal during save rolls back selection and staged data', () async {
    await prepareClient();
    await client.importText('trojan://fake@192.0.2.1:443#Previous');
    final file = File('${directory.path}/profiles.json');
    final original = await file.readAsBytes();
    bool staged() => directory.listSync().any((f) => f.path.endsWith('.tmp'));
    final imported = await client.importWireGuardFile(
      current: () {
        if (!staged()) return true;
        expect(client.profiles.single.name, 'Previous');
        expect(client.selected, 0);
        return false;
      },
    );
    expect(imported, isFalse);
    expect(client.profiles.single.name, 'Previous');
    expect(client.selected, 0);
    expect(staged(), isFalse);
    expect(await file.readAsBytes(), orderedEquals(original));
  });

  test('failed cleanup preserves the profile and redacts errors', () async {
    await prepareClient();
    final backup = client.exportBackup();
    await importFile();
    final profile = client.profiles.single;
    final file = File('${directory.path}/profiles.json');
    final original = await file.readAsBytes();
    forget = (targets) async {
      expect(targets, [profile.fingerprint]);
      throw PlatformException(code: 'vpn_error', message: config);
    };
    await expectLater(
      client.remove(0),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          isNot(contains('synthetic')),
        ),
      ),
    );
    forget = (_) async => '{"forgotten":false}';
    await expectLater(client.restoreBackup(backup), throwsFormatException);
    expect(identical(client.profiles.single, profile), isTrue);
    expect(client.selected, 0);
    expect(await file.readAsBytes(), orderedEquals(original));
    expect(calls, [
      'pickWireGuard',
      'wireguard',
      'forgetWireGuard',
      'forgetSource',
      'forgetWireGuard',
    ]);
  });

  test('wait for cleanup before removing a stopped profile', () async {
    await prepareClient();
    await importFile();
    final profile = client.profiles.single;
    final started = Completer<List<String>>();
    final done = Completer<String>();
    forget = (targets) {
      started.complete(targets);
      return done.future;
    };
    final removal = client.remove(0);
    expect(await started.future, [profile.fingerprint]);
    expect(identical(client.profiles.single, profile), isTrue);
    await client.reconnect();
    expect(calls, isNot(contains('connect')));
    done.complete('{"forgotten":true}');
    await removal;
    expect(client.profiles, isEmpty);
    final file = File('${directory.path}/profiles.json');
    expect(jsonDecode(await file.readAsString())['profiles'], isEmpty);
  });

  test('refuse removal during restore or while active', () async {
    await prepareClient();
    await importFile();
    for (final state in ['connecting', 'reconnecting', 'running']) {
      status = {
        'state': state,
        'activeProfile': client.profiles.single.fingerprint,
      };
      await client.refresh();
      await expectLater(client.remove(0), throwsFormatException);
      expect(client.profiles, hasLength(1));
    }
    expect(calls, isNot(contains('forgetWireGuard')));
  });

  test('removing the old file keeps a new session on the same peer', () async {
    await prepareClient();
    await importFile();
    final old = client.profiles.single;
    source = config.replaceFirst('synthetic-secret', 'synthetic-replacement');
    await importFile();
    final next = client.profiles.last;
    await client.reconnect();
    forget = (targets) async {
      expect(targets, [old.fingerprint]);
      return '{"forgotten":true}';
    };
    await client.remove(0);
    expect(client.running, isTrue);
    expect(client.activeProfile, next.fingerprint);
    expect(client.profiles.single.fingerprint, next.fingerprint);
    expect(client.selected, 0);
  });

  test('queued removal cannot delete a replacement with the same id', () async {
    await prepareClient();
    await importFile();
    final profile = client.profiles.single;
    final backup = jsonEncode({
      'format': 'velum-backup',
      'version': 2,
      'profiles': [
        {'id': profile.id, 'uri': 'trojan://fake@192.0.2.1:443#Replacement'},
      ],
    });
    forget = (targets) async {
      expect(targets, [profile.fingerprint]);
      return '{"forgotten":true}';
    };
    final replacement = client.restoreBackup(backup);
    final stale = expectLater(client.remove(0), throwsFormatException);
    await replacement;
    await stale;
    expect(client.profiles.single.name, 'Replacement');
    expect(calls, [
      'pickWireGuard',
      'wireguard',
      'forgetSource',
      'forgetWireGuard',
    ]);
  });

  test(
    'private file survives restart and cannot be shared or probed',
    () async {
      await prepareClient();
      await client.importText('trojan://fake@192.0.2.1:443#Previous');
      expect(await importFile(), isTrue);
      final profile = client.profiles.last;
      expect(client.selected, 1);
      expect(profile.server, '2001:db8::1');
      expect(wireGuardConfig(profile.uri) == config, isTrue);
      expect(() => client.exportProfile(1), throwsFormatException);
      expect(client.exportBackup, throwsFormatException);
      expect(() => describeMobileQr(profile.uri), throwsFormatException);
      await expectLater(client.importText(profile.uri), throwsFormatException);
      await expectLater(client.importWireGuard(config), throwsFormatException);
      final file = File('${directory.path}/profiles.json');
      final backup = jsonDecode(file.readAsStringSync())
        ..['format'] = 'velum-backup';
      await expectLater(
        client.restoreBackup(jsonEncode(backup)),
        throwsFormatException,
      );
      await client.pingProfiles([1]);
      var dialed = false;
      final probes = MobileProbes(
        client,
        connect: (_, _) {
          dialed = true;
          throw StateError('unexpected TCP');
        },
      );
      await probes.start([profile]);
      expect(dialed, isFalse);
      probes.dispose();
      expect(calls, ['pickWireGuard', 'wireguard']);
      await expectLater(importFile(), throwsFormatException);
      client.dispose();
      calls.clear();
      client = await createAndroidClient();
      await client.initialize();
      expect(client.profiles, hasLength(2));
      expect(client.selected, 1);
      expect(client.profiles.last.uri == profile.uri, isTrue);
      await client.toggle();
      expect(calls, ['directory', 'status', 'mode', 'connect']);
      expect(client.activeProfile, profile.fingerprint);
    },
  );

  test(
    'cancel, non-file payloads and UTF-8 byte limit precede local validation',
    () async {
      await prepareClient();
      pick = () async => null;
      expect(await importFile(), isFalse);
      pick = () async => source;
      final padding = 'x' * (wireGuardLimit - config.length - 3);
      final full = '$config#я$padding';
      for (final invalid in [
        '',
        'wireguard://192.0.2.1:1/QQ',
        'https://example.invalid',
        '${full}x',
      ]) {
        source = invalid;
        await expectLater(importFile(), throwsFormatException);
      }
      expect(calls, everyElement('pickWireGuard'));
      expect(client.profiles, isEmpty);
      source = full;
      expect(utf8.encode(source), hasLength(wireGuardLimit));
      expect(await importFile(), isTrue);
      expect(calls.last, 'wireguard');
    },
  );

  test(
    'platform failures and invalid validation results never echo file contents',
    () async {
      await prepareClient();
      final rejected = throwsA(
        isA<FormatException>().having(
          (error) => error.toString(),
          'message',
          isNot(contains('synthetic')),
        ),
      );
      pick = () async =>
          throw PlatformException(code: 'invalid', message: config);
      await expectLater(importFile(), rejected);
      pick = () async => source;
      for (final response in [
        'synthetic-secret',
        '{"state":"running"}',
        '{"endpoint":"synthetic-secret:51820"}',
        '{"endpoint":"192.0.2.1:0"}',
        '{"endpoint":"192.0.2.1:51820","extra":"synthetic-secret"}',
      ]) {
        validate = () => response;
        await expectLater(importFile(), rejected);
      }
      validate = () =>
          throw PlatformException(code: 'vpn_error', message: config);
      await expectLater(importFile(), rejected);
      expect(client.profiles, isEmpty);
    },
  );

  test(
    'unsafe settings reject a handover before VPN consent or teardown',
    () async {
      await prepareClient();
      await client.importText('trojan://fake@192.0.2.1:443#Active');
      await client.reconnect();
      await importFile();
      final previous = client.profiles.first.fingerprint;
      expect(client.selected, 0);
      Future<void> blocked(String reason, {bool checkScope = false}) async {
        calls.clear();
        await client.activateProfile(1);
        expect(calls, [if (checkScope) 'mode', 'status']);
        expect(client.message, contains(reason));
        expect(client.message, isNot(contains('synthetic')));
        expect(client.running, isTrue);
        expect(client.activeProfile, previous);
        expect(client.selected, 0);
      }

      await client.saveSettings({'ipv6': false});
      await blocked('IPv6');
      await client.saveSettings({'ipv6': true});
      await client.saveExclusions('example.org');
      await blocked('исключения');
      await client.saveExclusions('');
      await client.saveSettings({
        'routeMode': 'rules',
        'rules': [
          {'type': 'domain', 'value': 'example.org', 'action': 'direct'},
        ],
      });
      await blocked('Напрямую');
      await client.saveSettings({'routeMode': 'global'});
      for (final mode in ['only', 'except', 'invalid', null]) {
        scope = mode;
        await blocked(
          scope == null ? 'проверить' : 'Все приложения',
          checkScope: true,
        );
      }
      scope = 'all';
      calls.clear();
      await client.activateProfile(1);
      expect(calls, ['mode', 'connect']);
      expect(client.selected, 1);
      expect(client.activeProfile, client.profiles.last.fingerprint);
    },
  );

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> openImport(WidgetTester tester) async {
    await prepareClient();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MobileApp(client: client));
    await tester.pumpAndSettle();
    await tap(tester, find.byType(NavigationDestination).at(1));
    await tap(tester, find.byTooltip('Добавить сервер или подписку'));
  }

  testWidgets(
    'private file confirmation leads to one-tap VPN and no QR or TCP action',
    (tester) async {
      await openImport(tester);
      await tap(tester, find.text('WireGuard · .conf'));
      expect(find.textContaining('закрытый ключ'), findsOneWidget);
      expect(find.textContaining('Все приложения'), findsOneWidget);
      expect(calls, isEmpty);
      await tap(tester, find.text('Выбрать .conf'));
      // Let the real app-private file write finish under the widget test clock.
      for (
        var i = 0;
        i < 100 && find.byType(ArenaImport).evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
      }
      expect(calls, ['pickWireGuard', 'wireguard']);
      expect(find.byType(ArenaImport), findsNothing);
      expect(find.text('WireGuard · UDP'), findsOneWidget);
      expect(client.busy, isFalse);
      expect(client.state, 'disconnected');
      expect(
        tester.widget<InkWell>(find.byKey(const ValueKey('arena-power'))).onTap,
        isNotNull,
      );
      await tap(tester, find.byKey(const ValueKey('arena-power')));
      expect(calls, ['pickWireGuard', 'wireguard', 'mode', 'connect']);
      expect(find.text('Туннель запущен'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      await tap(tester, find.byType(NavigationDestination).at(1));
      await tap(tester, find.byTooltip('Действия с сервером'));
      expect(find.text('QR-код'), findsNothing);
      expect(find.text('Проверить TCP'), findsNothing);
      await tap(tester, find.text('Параметры сервера'));
      expect(find.textContaining('Ключи WireGuard скрыты'), findsOneWidget);
      expect(find.textContaining('wireguard://'), findsNothing);
      expect(find.textContaining('synthetic'), findsNothing);
      expect(find.textContaining('SNI'), findsNothing);
    },
  );

  testWidgets(
    'pasted keys stay hidden and a picker result after dismissal is ignored',
    (tester) async {
      final pending = Completer<String?>();
      pick = () => pending.future;
      await openImport(tester);
      await tester.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        config,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('synthetic'), findsNothing);
      expect(find.text(wireGuardFileOnly), findsOneWidget);
      await tap(tester, find.text('WireGuard · .conf'));
      await tap(tester, find.text('Выбрать .conf'));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      pending.complete(config);
      await tester.pumpAndSettle();
      expect(calls, ['pickWireGuard']);
      expect(client.profiles, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
