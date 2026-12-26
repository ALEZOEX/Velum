import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

const _source = 'https://feed.invalid/private-path?key=private-token';
const _agent = 'private-agent/2';
const _title = 'private-title';
final _encodedTitle = base64.encode(utf8.encode(_title));
const _link =
    'trojan://private-key@node.invalid:443?sni=tls.invalid#private-label';

class _Headers extends Fake implements HttpHeaders {
  @override
  String? value(String name) => switch (name) {
    'profile-title' => 'base64:$_encodedTitle',
    'support-url' => 'https://support.invalid/private-help',
    'profile-web-page-url' => 'https://page.invalid/private-account',
    'announce' => 'private-announcement',
    _ => null,
  };

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    expect(name, HttpHeaders.userAgentHeader);
    expect(value, _agent);
  }
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(String body) : super(Stream.value(utf8.encode(body)));
  @override
  final headers = _Headers();
  @override
  int get statusCode => 200;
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
    expect(url.toString(), _source);
    return _Request(body);
  }

  @override
  void close({bool force = false}) {}
}

// Let the real import and refresh transactions complete without disk I/O.
class _Directory extends Fake implements Directory {
  @override
  String get path => 'unused';
  @override
  Future<Directory> create({bool recursive = false}) async => this;
}

class _File extends Fake implements File {
  _File(this.path);
  @override
  final String path;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _Sink();
  @override
  Future<File> rename(String newPath) async => _File(newPath);
  @override
  Future<bool> exists() async => false;
}

class _Sink extends Fake implements RandomAccessFile {
  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async => this;
  @override
  Future<RandomAccessFile> flush() async => this;
  @override
  Future<void> close() async {}
}

Future<void> _withFeed(String body, Future<void> Function() action) =>
    IOOverrides.runZoned(
      () =>
          HttpOverrides.runZoned(action, createHttpClient: (_) => _Http(body)),
      createFile: _File.new,
    );

void main() {
  testWidgets('subscription diagnostics keep only counts after a bad refresh', (
    tester,
  ) async {
    final client = (await tester.runAsync(() async {
      final client = VelumClient.android(
        directory: _Directory(),
        request: (_, _) => fail('Unexpected platform call'),
      );
      await _withFeed(
        '$_link\n$_link\nvless://private-id@node.invalid:443?serverName=edge.invalid#private-name',
        () => client.importText(_source, userAgent: _agent),
      );
      return client;
    }))!;
    addTearDown(client.dispose);
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final sub = client.subscriptions.single;
    expect(sub.title, _title);
    expect(sub.supportUrl, contains('private-help'));
    expect(sub.webpageUrl, contains('private-account'));
    expect(sub.announceText, 'private-announcement');
    expect(sub.userAgent, _agent);
    expect(client.profiles.map((p) => p.sni), ['tls.invalid', 'edge.invalid']);
    expect(
      client.lastImportSummary,
      'Импортировано 2 из 3. Пропущено дублей 1.',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      ),
    );
    Future<void> copy(String status) async {
      final button = find.text('Скопировать сводку без личных данных');
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      final before = copies.length;
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(copies, hasLength(before + 1));
      expect(
        copies.last,
        [
          'Velum · Профилей без фильтров · 2',
          status,
          'Последний успешный импорт · 2 из 3 распознанных записей. Дублей · 1',
          'Формат последнего импорта · Ссылки',
          'Нестандартный User-Agent сейчас · да',
        ].join('\n'),
      );
    }

    expect(copies, isEmpty);
    await copy('Ошибка обновления не зарегистрирована.');
    const expectedError =
        'Импорт отменён. Некорректная запись 2 из 2. Проверьте протокол и формат ссылки.';
    await tester.runAsync(
      () => expectLater(
        _withFeed(
          '$_link\nprivate-broken://bad.invalid/private-field',
          () => client.updateSubscription(sub.id),
        ),
        throwsA(
          isA<FormatException>()
              .having((e) => e.source, 'source', isNull)
              .having((e) => e.message, 'message', expectedError),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(client.subscriptions.single.error, expectedError);
    expect(client.message, client.subscriptions.single.error);
    expect(client.logs, isEmpty);
    await copy(
      'Импорт отменён. Некорректная запись 2 из 2. Проверьте формат подписки. Прежний список сохранён.',
    );
    expect(copies, hasLength(2));
  });
}
