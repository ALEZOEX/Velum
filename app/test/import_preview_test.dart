import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/import_preview.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';
const _tcp = 'vless://$_uuid@192.0.2.1:443?type=tcp';
const _xhttp = 'vless://$_uuid@192.0.2.1:443?type=splithttp';
const _trojan = 'trojan://synthetic-secret@192.0.2.2:443';
const _subscription = 'https://sub.invalid/hidden-path?key=synthetic-secret';

class _Client extends Fake implements VelumClient {
  @override
  final subscriptions = <Subscription>[];
  _Client({this.androidVpn = false});
  @override
  final bool androidVpn;
  @override
  bool get supportsSubscriptionRouting => androidVpn;
  @override
  final profiles = <Profile>[];
  @override
  String get lastImportSummary => '';
  final imported = <String>[];
  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imported.add(text);
  }
}

Future<void> _open(WidgetTester tester, _Client client) async {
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
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

final _field = find.byKey(const ValueKey('arena-import-input'));

void _expectHidden(WidgetTester tester) {
  expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
  for (final secret in [
    _uuid,
    'synthetic-secret',
    'hidden-path',
    'hidden-label',
  ]) {
    expect(find.textContaining(secret, findRichText: true), findsNothing);
  }
}

void main() {
  testWidgets(
    'explicit paste previews only new profiles before manual import',
    (tester) async {
      const paste = '$_tcp#hidden-label\n$_xhttp#one\n$_xhttp#two\n$_trojan';
      final client = _Client()
        ..profiles.addAll([
          const Profile('$_tcp#saved', 'saved'),
          const Profile(_trojan, 'remote', subscriptionId: 'provider'),
        ]);
      var reads = 0;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method != 'Clipboard.getData') return null;
        reads++;
        return {'text': paste};
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await _open(tester, client);
      expect(reads, 0);
      await tester.tap(find.text('Вставить'));
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(find.textContaining('новых профилей — 2 из 4'), findsOneWidget);
      expect(find.text('VLESS 1 · TROJAN 1\nXHTTP 1 · TCP 1'), findsOneWidget);
      expect(find.textContaining('Пропустим дубликаты (2)'), findsOneWidget);
      _expectHidden(tester);
      expect(client.imported, isEmpty);
      final submit = find.text('Добавить сервер');
      await tester.ensureVisible(submit);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(client.imported, [paste]);
    },
  );

  testWidgets('encoded lists and Xray keep transport and label semantics', (
    tester,
  ) async {
    final client = _Client(androidVpn: true);
    await _open(tester, client);
    final legacy = base64.encode(
      utf8.encode(
        jsonEncode({
          'add': '192.0.2.3',
          'port': 443,
          'id': _uuid,
          'net': 'grpc',
        }),
      ),
    );
    final encoded = base64.encode(
      utf8.encode('$_tcp\nvmess://$legacy\n$_xhttp'),
    );
    await tester.enterText(_field, encoded);
    await tester.pumpAndSettle();
    expect(find.textContaining('Ссылки в Base64'), findsOneWidget);
    expect(find.textContaining('TCP 1 · gRPC 1 · XHTTP 1'), findsOneWidget);
    expect(find.textContaining(encoded), findsNothing);
    _expectHidden(tester);

    final xray = [
      for (final label in ['hidden-label', 'another', 'another'])
        {
          'remarks': label,
          'protocol': 'vless',
          'settings': {'address': '192.0.2.1', 'port': 443, 'id': _uuid},
          'streamSettings': {'network': 'xhttp', 'security': 'tls'},
        },
    ];
    await tester.enterText(_field, jsonEncode(xray));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('JSON Xray · новых профилей — 2 из 3'),
      findsOneWidget,
    );
    expect(find.text('VLESS 2\nXHTTP 2'), findsOneWidget);
    expect(find.textContaining('Пропустим дубликаты (1)'), findsOneWidget);
    _expectHidden(tester);
    expect(client.imported, isEmpty);
  });

  testWidgets('HTTPS source is distinguished from a labelled HTTPS proxy', (
    tester,
  ) async {
    final client = _Client(androidVpn: true);
    await _open(tester, client);
    await tester.enterText(_field, 'https://proxy.invalid:443#hidden-label');
    await tester.pumpAndSettle();
    expect(find.text('HTTPS 1\nTCP 1'), findsOneWidget);
    expect(find.text('Добавить сервер'), findsOneWidget);
    await tester.enterText(_field, 'velum://add/$_subscription');
    await tester.pumpAndSettle();
    expect(find.text('HTTPS-подписка'), findsOneWidget);
    expect(find.textContaining('после подтверждения'), findsOneWidget);
    expect(find.text('Добавить провайдера'), findsOneWidget);
    expect(find.textContaining('TCP 1'), findsNothing);
    expect(find.textContaining('новых профилей'), findsNothing);
    _expectHidden(tester);
    expect(client.imported, isEmpty);
  });

  testWidgets('invalid or edited input does not keep a stale summary', (
    tester,
  ) async {
    final client = _Client();
    await _open(tester, client);
    await tester.enterText(_field, '$_trojan?type=synthetic-secret');
    await tester.pumpAndSettle();
    expect(find.text('TROJAN 1\nПрочие 1'), findsOneWidget);
    _expectHidden(tester);
    await tester.enterText(_field, '$_trojan\ninvalid://synthetic-secret');
    await tester.pumpAndSettle();
    expect(find.textContaining('TROJAN'), findsNothing);
    expect(find.text('Не удалось распознать данные'), findsOneWidget);
    _expectHidden(tester);
    await tester.enterText(_field, 'a');
    await tester.pump();
    expect(find.text('Проверяем данные…'), findsOneWidget);
    await tester.tap(find.text('Очистить'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Ожидание ссылки'), findsOneWidget);
    expect(client.imported, isEmpty);
  });

  test('large lists use the same counters and report storage limits', () async {
    final text = List.generate(500, (i) => '$_tcp&path=/$i').join('\n');
    final parsed = await parseImportDraft(text);
    final preview = ImportPreview.local(parsed!, [
      const Profile(_trojan, 'existing'),
    ]);
    expect(preview.title, contains('новых профилей — 500 из 500'));
    expect(preview.detail, 'VLESS 500\nTCP 500');
    expect(preview.warning, contains('Лимит — 500 профилей'));
  });
}
