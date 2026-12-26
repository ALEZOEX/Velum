import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';
import 'package:velum/subscription_review_dialog.dart';

const _url = 'https://feed.invalid/list';

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  String? value(String name) => null;
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(String body) : super(Stream.value(utf8.encode(body)));
  @override
  int get statusCode => 200;
  @override
  final headers = _Headers();
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.body);
  final String body;
  @override
  bool followRedirects = true;
  @override
  final headers = _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(body);
}

class _Http extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Http(this.body);
  final String body;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url.toString(), _url);
    return _Request(body);
  }

  @override
  void close({bool force = false}) {}
}

// Adjacent labels share the entire connection. Other pairs differ only in
// one field, so neither the name nor any single transport option is unique.
String _link(int index) {
  final variant = index ~/ 3;
  final security = variant.isEven
      ? 'tls'
      : 'reality&fp=chrome&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
  return 'vless://00000000-0000-4000-8000-00000000000${variant >> 1 & 1}'
      '@192.0.2.${1 + (variant >> 2 & 1)}:443?type=xhttp&security=$security'
      '&sni=s${variant >> 3 & 1}.invalid&host=h${variant >> 4 & 1}.invalid'
      '&path=%2Fedge${variant >> 5 & 1}#Node-${index % 3}';
}

void main() {
  testWidgets('Only a complete 188-link reply yields copyable counts', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('velum-review-');
    addTearDown(() => directory.deleteSync(recursive: true));
    const source = Subscription(id: 'feed', title: 'PrivateFeed', url: _url);
    final client = VelumClient.android(
      directory: directory,
      request: (_, _) => fail('Unexpected platform call'),
    )..subscriptions.add(source);
    addTearDown(client.dispose);

    const endpoint = 'trojan://PrivatePassword@edge.invalid';
    const first = '$endpoint:443?type=tcp&SNI=Private.invalid#PrivateLabel';
    const second =
        '$endpoint:8443?type=xhttp&serverName=private.invalid#PrivateLabel';
    final rows = [
      for (var i = 0; i < 94; i++) ...[first, second],
    ];
    final invalid = [...rows]..last = 'unknown://PrivateToken@edge.invalid:443';
    final review = (await tester.runAsync(() async {
      preview(List<String> reply) => HttpOverrides.runZoned(
        () => client.previewSubscription(source),
        createHttpClient: (_) => _Http(reply.join('\n')),
      );
      await expectLater(
        preview(invalid),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Импорт отменён. Некорректная запись 188 из 188. '
                'Проверьте протокол и формат ссылки.',
          ),
        ),
      );
      return preview(rows);
    }))!;

    final writes = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          writes.add(call.arguments['text'] as String);
        }
        return null;
      },
    );
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final dialog = showSubscriptionReview(
      tester.element(find.byType(Scaffold)),
      customAgent: false,
      fetch: (_) async => review,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    final copy = find.text('Скопировать сводку проверки');
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(writes, [
      'Velum · Проверка подписки без сохранения\n'
          'Ранее — 0 · Получено — 188\n'
          'К импорту — 2 · Дубликаты — 186\n'
          'С SNI — 2\n'
          'TCP — 1 · XHTTP — 1\n'
          'Формат — Ссылки',
    ]);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(await dialog, isFalse);
    expect(client.profiles, isEmpty);
    expect(client.subscriptions.single, same(source));
  });

  testWidgets('Mixed preview counts agree with the saved subscription card', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('velum-counts-');
    addTearDown(() => directory.deleteSync(recursive: true));
    const source = Subscription(id: 'mixed', title: 'Mixed', url: _url);
    final client = VelumClient.android(
      directory: directory,
      request: (_, _) => fail('Unexpected platform call'),
    )..subscriptions.add(source);
    addTearDown(client.dispose);

    // Label-only variants count separately. Transport names in labels and
    // repeated endpoints do not change the transport or add an explicit SNI.
    final rows = [
      for (var i = 0; i < 180; i++)
        if (i < 90)
          _link(i).replaceFirst('type=xhttp', 'type=tcp')
        else
          _link(i),
      for (final port in [1080, 1081, 1082, 1083])
        'socks5://proxy.invalid:$port#Telegram-XHTTP',
      'https://proxy.invalid:443#Telegram-SNI',
      'http://proxy.invalid:8080#Telegram-TCP',
    ];
    final body = [...rows, rows.first, rows.last].join('\n');
    final review = (await tester.runAsync(
      () => HttpOverrides.runZoned(
        () => client.previewSubscription(source),
        createHttpClient: (_) => _Http(body),
      ),
    ))!;
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final dialog = showSubscriptionReview(
      tester.element(find.byType(Scaffold)),
      customAgent: false,
      fetch: (_) async => review,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'Ранее — 0 · Получено — 188\n'
        'К импорту — 186 · Дубликаты — 2\n'
        'С SNI — 180\n'
        'TCP — 96 · XHTTP — 90\n',
      ),
      findsOneWidget,
    );
    expect(client.profiles, isEmpty);
    // The approval writes the reviewed rows to the temporary directory.
    final save = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Сохранить'),
    );
    await tester.runAsync(() async => save.onPressed!());
    expect(await dialog, isTrue);
    await tester.pumpAndSettle();
    expect(client.profiles.map((profile) => profile.uri), rows);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MobileSubscriptions(
            client: client,
            onImport: () => fail('Unexpected import'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Серверы · 186'), findsOneWidget);
    expect(
      find.text(
        'Распознано записей в ответе провайдера · 188\n'
        'Импортировано 186. Пропущено дублей 2.',
      ),
      findsOneWidget,
    );
  });

  test(
    'Shared endpoints retain 188 identities through refresh and restart',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-shared-');
      addTearDown(() => directory.delete(recursive: true));
      final rows = List.generate(188, _link);
      const chosen = 113;
      final updated = rows.reversed.toList();
      final selected = updated.indexOf(rows[chosen]);
      updated[selected] = '${rows[chosen].split('#').first}#Renamed';
      var body = rows.join('\n');
      late List<String> ids;

      await HttpOverrides.runZoned(() async {
        for (final restart in [false, true]) {
          final client = VelumClient.android(
            directory: directory,
            request: (_, _) async => {'state': 'disconnected'},
          );
          try {
            await client.initialize();
            if (!restart) {
              await client.importText(_url);
              expect(client.profiles.map((p) => p.uri), rows);
              ids = client.profiles.map((p) => p.id).toList();
              expect(ids.toSet(), hasLength(188));
              await client.select(chosen);
              await client.toggleFavorite(chosen);
              await client.rename(chosen, 'Дом');
              body = base64.encode(
                utf8.encode(
                  [...updated, updated[selected], updated.first].join('\n'),
                ),
              );
              await client.updateSubscription(client.subscriptions.single.id);
            }
            expect(client.profiles.map((p) => p.uri), updated);
            expect(client.profiles.map((p) => p.id), ids.reversed);
            expect(client.selected, selected);
            expect(client.profiles[client.selected].name, 'Дом');
            expect(
              client.profiles.where((p) => p.favorite).single.id,
              ids[chosen],
            );
          } finally {
            await client.shutdown();
            client.dispose();
          }
        }
      }, createHttpClient: (_) => _Http(body));
    },
  );
}
