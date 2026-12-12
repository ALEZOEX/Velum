import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/arena_inspector.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/wireguard.dart';

const config = '''[Interface]
PrivateKey=synthetic-local-test-only
Address=10.77.0.2
DNS=10.77.0.1
[Peer]
PublicKey=synthetic-public
PresharedKey=synthetic-shared
Endpoint=[2001:db8::1]:51820
AllowedIPs=10.77.0.0/24
''';

void main() {
  late Directory dir;
  late VelumClient client;
  final calls = <String>[];
  var fail = false;
  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic>? body,
  ) async {
    calls.add(method);
    if (method == 'wireguard') {
      expect(body?.keys, ['config']);
      expect(body?['config'] == config, isTrue);
      if (fail) throw const FormatException('Профиль отклонён');
      return {'endpoint': '[2001:db8::1]:51820'};
    }
    if (method == 'connect') {
      expect(body?['uri'] == client.profiles.single.uri, isTrue);
      expect(body?['settings'].containsKey('routeProfiles'), isFalse);
      return {
        'state': 'running',
        'mode': 'proxy',
        'activeProfile': client.profiles.single.fingerprint,
      };
    }
    throw StateError(method);
  }

  setUp(() {
    calls.clear();
    fail = false;
    dir = Directory.systemTemp.createTempSync('desktop-wg');
    client = VelumClient(directory: dir, daemonRequest: request);
  });
  tearDown(() {
    client.dispose();
    dir.deleteSync(recursive: true);
  });

  test('private URI validates and connects, never probes or shares', () async {
    await client.importWireGuard(config, title: 'My peer');
    final p = client.profiles.single;
    expect(p.wireGuard, isTrue);
    expect(p.server, '2001:db8::1');
    expect(p.port, 51820);
    expect(p.name, 'My peer');
    expect(p.tcpProbeSupported, isFalse);
    expect(wireGuardConfig(p.uri) == config, isTrue);
    await client.pingProfiles();
    expect(calls, ['wireguard']);
    expect(() => client.exportProfile(0), throwsFormatException);
    expect(
      () => parseSubscription(p.uri, subscriptionId: 'feed'),
      throwsFormatException,
    );
    await expectLater(client.importText(p.uri), throwsFormatException);
    await expectLater(
      client.edit(0, 'socks://example.test:1080', 'x'),
      throwsFormatException,
    );
    await expectLater(client.importWireGuard(config), throwsFormatException);
    await client.reconnect();
    expect(calls, ['wireguard', 'wireguard', 'connect']);
    expect(client.running, isTrue);
  });

  test('validate backup before replacing profiles and reject Android or feed imports', () async {
    await client.importWireGuard(config);
    final backup = client.exportBackup();
    final json = jsonDecode(backup);
    json['profiles'][0]['uri'] = client.profiles.single.uri.replaceFirst(
      'db8::1',
      'db8::2',
    );
    await client.remove(0);
    await expectLater(
      client.restoreBackup(jsonEncode(json)),
      throwsFormatException,
    );
    fail = true;
    await expectLater(client.restoreBackup(backup), throwsFormatException);
    expect(client.profiles, isEmpty);
    fail = false;
    await client.restoreBackup(backup);
    expect(client.profiles.single.wireGuard, isTrue);
    final android = VelumClient.android(directory: dir, request: request);
    addTearDown(android.dispose);
    final count = calls.length;
    await expectLater(android.importWireGuard(config), throwsFormatException);
    await expectLater(android.restoreBackup(backup), throwsFormatException);
    await expectLater(
      client.importWireGuard(config + 'x' * wireGuardLimit),
      throwsFormatException,
    );
    expect(calls, hasLength(count));
  });

  testWidgets(
    'pasted WireGuard is hidden before confirmation and in inspector',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () => showArenaImport(context, client),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        config,
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('synthetic'), findsNothing);
      expect(find.byKey(const ValueKey('arena-import-input')), findsNothing);
      expect(calls, isEmpty);
      await tester.ensureVisible(find.text('Добавить WireGuard'));
      await tester.tap(find.text('Добавить WireGuard'));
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
      expect(find.byType(ArenaImport), findsNothing);
      expect(calls, ['wireguard']);
      expect(client.profiles, hasLength(1));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaInspector(client: client, index: 0, onAction: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);
      expect(find.textContaining('wireguard://'), findsNothing);
      expect(find.textContaining('synthetic'), findsNothing);
      expect(find.textContaining('AllowedIPs'), findsOneWidget);
      expect(find.text('Копировать'), findsNothing);
      expect(find.text('Изменить профиль'), findsNothing);
    },
  );
}
