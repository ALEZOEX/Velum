import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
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

Future<T> _serve<T>(Iterable<String> rows, Future<T> Function() action) =>
    HttpOverrides.runZoned(
      action,
      createHttpClient: (_) => _Http(rows.join('\n')),
    );

void main() {
  for (final remove in [false, true]) {
    final change = remove ? 'deletion' : 'refresh';
    testWidgets('188 to 2 confirmation cannot override a concurrent $change', (
      tester,
    ) async {
      final directory = Directory.systemTemp.createTempSync('velum-confirm-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final client = (await tester.runAsync(
        () async => VelumClient.android(
          directory: directory,
          request: (_, _) => fail('Unexpected platform call'),
        ),
      ))!;
      addTearDown(client.dispose);
      final rows = List.generate(
        188,
        (i) => 'trojan://synthetic@s$i.invalid:443#N$i',
      );
      final review = (await tester.runAsync(() async {
        await _serve(rows, () => client.importText(_url));
        return _serve(
          rows.take(2),
          () => client.previewSubscription(client.subscriptions.single),
        );
      }))!;
      final id = client.subscriptions.single.id;
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final result = showSubscriptionReview(
        tester.element(find.byType(Scaffold)),
        customAgent: false,
        fetch: (_) async => review,
      );
      await tester.pumpAndSettle();

      Future<void> tap(String label) async {
        final target = find.text(label);
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap('Проверить');
      await tap('Сохранить');
      expect(find.text('Было 188, останется 2.'), findsOneWidget);
      expect(client.profiles, hasLength(188));
      await tester.runAsync(() async {
        if (remove) {
          await client.removeSubscription(id);
        } else {
          await _serve(rows.reversed, () => client.updateSubscription(id));
        }
      });
      expect(client.subscriptions, hasLength(remove ? 0 : 1));
      expect(client.profiles, hasLength(remove ? 0 : 188));
      if (!remove) expect(client.profiles.first.uri, rows.last);
      final saved = File('${directory.path}/profiles.json');
      final before = saved.readAsStringSync();
      final profiles = client.profiles.toList();

      await tap('Заменить список');
      // Drain the client's real write queue before checking dialog feedback.
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.textContaining('Проверьте ответ заново.'), findsOneWidget);
      expect(find.text('Сохранить'), findsNothing);
      expect(find.text('Проверить'), findsOneWidget);
      expect(client.subscriptions, hasLength(remove ? 0 : 1));
      expect(client.profiles, profiles);
      expect(saved.readAsStringSync(), before);
      await tap('Отмена');
      expect(await result, isFalse);
    });
  }
}
