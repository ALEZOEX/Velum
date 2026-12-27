import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

String _feed() => jsonEncode([
  for (var i = 0; i < 188; i++)
    {
      'tag': 'Сервер №$i',
      'protocol': 'vless',
      'settings': {
        'address': '192.0.2.1',
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
        'encryption': 'none',
      },
      'streamSettings': {
        'network': i.isEven ? 'tcp' : 'xhttp',
        'security': 'tls',
        // The second half repeats endpoints with distinct JSON labels.
        'tlsSettings': {'serverName': 'edge${i % 94}.invalid'},
        if (i.isOdd) 'xhttpSettings': {'path': '/edge', 'host': 'cdn.invalid'},
      },
    },
]);

void main() {
  testWidgets('Offline JSON file keeps all labelled profiles on re-import', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('velum-offline-');
    final client = VelumClient.android(
      directory: directory,
      request: (method, body) async => fail('Unexpected call $method'),
    );
    addTearDown(() {
      client.dispose();
      directory.deleteSync(recursive: true);
    });
    final body = _feed();
    final expected = parseSubscription(body);
    expect(expected.profiles, hasLength(188));
    final file = File('${directory.path}/подписка.json')
      ..writeAsStringSync(body);
    final saved = File('${directory.path}/profiles.json');
    const channel = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? selection;
    var picks = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickProfiles');
      expect(call.arguments, isNull);
      picks++;
      return selection == null ? null : File(selection).readAsBytesSync();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showArenaImport(context, client),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    Future<void> tap(String label) async {
      final button = find.text(label);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    // File I/O and the large-draft isolate run outside the widget test clock.
    Future<void> waitFor(String text) async {
      final target = find.textContaining(text);
      for (var i = 0; i < 250 && target.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
      }
      expect(target, findsOneWidget);
    }

    await tap('Open');
    await tap('Файл');
    expect(picks, 1);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    selection = file.path;
    await tap('Файл');
    await waitFor('новых профилей — 188 из 188');
    expect(find.textContaining('TCP 94 · XHTTP 94'), findsOneWidget);
    expect(find.textContaining('Сервер №'), findsNothing);
    expect(find.textContaining('.invalid'), findsNothing);
    expect(client.profiles, isEmpty);
    expect(saved.existsSync(), isFalse);
    await tap('Добавить сервер');
    await waitFor('Импортировано 188 из 188');
    final rows = expected.profiles.map((p) => p.toJson()).toList();
    expect(jsonDecode(saved.readAsStringSync())['profiles'], rows);
    for (final (i, profile) in client.profiles.indexed) {
      expect(profile.name, 'Сервер №$i');
      expect(profile.sni, 'edge${i % 94}.invalid');
    }

    await tap('Open');
    await tap('Файл');
    await waitFor('новых профилей — 0 из 188');
    expect(find.textContaining('Пропустим дубликаты (188)'), findsOneWidget);
    await tap('Добавить сервер');
    await waitFor('Импортировано 0 из 188');
    expect(client.profiles.map((p) => p.toJson()), rows);
    expect(jsonDecode(saved.readAsStringSync())['profiles'], rows);
    expect(client.subscriptions, isEmpty);

    await tap('Open');
    file.writeAsStringSync('x' * (maxImportBytes + 1));
    await tap('Файл');
    await waitFor('Файл слишком большой.');
    file.writeAsStringSync(
      List.generate(313, (i) => 'trojan://pass@new$i.invalid:443').join('\n'),
    );
    await tap('Файл');
    await waitFor('Не хватает места.');
    await tap('Добавить сервер');
    expect(find.text('Лимит — 500 профилей.'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ArenaImport), findsNothing);
    expect(client.profiles.map((p) => p.toJson()), rows);
    expect(jsonDecode(saved.readAsStringSync())['profiles'], rows);
  });
}
