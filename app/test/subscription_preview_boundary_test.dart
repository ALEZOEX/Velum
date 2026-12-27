import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

const _source = Subscription(
  id: 'fixture',
  title: 'PrivateTitle',
  url: 'https://feed.invalid/PrivatePath',
  userAgent: 'PrivateAgent/1',
);

class _Headers extends Fake implements HttpHeaders {
  @override
  String? value(String name) => name == 'announce' ? 'PrivateNotice' : null;

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    expect(name, HttpHeaders.userAgentHeader);
    expect(value, _source.userAgent);
  }
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response()
    : super(
        Stream.value(
          utf8.encode('trojan://PrivateKey@edge.invalid:443#PrivateLabel'),
        ),
      );

  @override
  int get statusCode => 200;

  @override
  final headers = _Headers();
}

class _Request extends Fake implements HttpClientRequest {
  @override
  bool followRedirects = true;

  @override
  final headers = _Headers();

  @override
  Future<HttpClientResponse> close() async => _Response();
}

class _Http extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Http(this.failRequest);

  final bool failRequest;
  bool closed = false;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url.toString(), _source.url);
    if (failRequest) throw FormatException('PrivateFailure $url');
    return _Request();
  }

  @override
  void close({bool force = false}) => closed = true;
}

void main() {
  late VelumClient client;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('velum-review-');
    addTearDown(() => directory.delete(recursive: true));
    client = VelumClient.android(
      directory: directory,
      request: (_, _) => fail('Unexpected platform call'),
    )..subscriptions.add(_source);
    addTearDown(client.dispose);
  });

  testWidgets(
    'transport failure and retry expose only safe live announcements, Escape discards the result',
    (tester) async {
      final requests = <_Http>[];
      late Future<SubscriptionReview?> pending;
      late SubscriptionReview preview;
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final saved = showSubscriptionReview(
        tester.element(find.byType(Scaffold)),
        customAgent: true,
        fetch: (agent, _) async {
          final http = _Http(requests.isEmpty);
          requests.add(http);
          Future<SubscriptionReview> request() => HttpOverrides.runZoned(
            () => client.previewSubscription(_source, userAgent: agent),
            createHttpClient: (_) => http,
          );
          if (http.failRequest) return request();
          pending = tester.runAsync(request);
          return preview = (await pending)!;
        },
      );
      await tester.pumpAndSettle();
      for (final message in [
        'Не удалось загрузить подписку',
        'К импорту — 1',
      ]) {
        await tester.tap(find.text('Проверить'));
        if (requests.length == 2) await pending;
        await tester.pumpAndSettle();
        final text = find.textContaining(message);
        expect(text, findsOneWidget);
        await tester.ensureVisible(text);
        await tester.pumpAndSettle();
        final announcement = find.bySemanticsLabel(RegExp(message));
        expect(announcement, findsOneWidget);
        expect(
          tester.getSemantics(announcement).flagsCollection.isLiveRegion,
          isTrue,
        );
        expect(find.bySemanticsLabel(RegExp('Private|invalid')), findsNothing);
        expect(find.textContaining(RegExp('Private|invalid')), findsNothing);
        expect(requests.last.closed, isTrue);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(await saved, isFalse);
      await expectLater(preview.apply(), throwsFormatException);
      expect(client.subscriptions.single, same(_source));
      expect(client.profiles, isEmpty);
      expect(client.message, isEmpty);
    },
  );

  test(
    'profile count drift rejects approval and permits a fresh comparison',
    () async {
      Future<SubscriptionReview> check() => HttpOverrides.runZoned(
        () => client.previewSubscription(_source),
        createHttpClient: (_) => _Http(false),
      );
      client.profiles.add(
        parseProfile(
          'trojan://old@old.invalid:443',
          subscriptionId: _source.id,
        ),
      );
      final review = await check();
      await client.remove(0);
      await expectLater(review.apply(), throwsFormatException);
      expect(client.profiles, isEmpty);
      final retry = await check();
      expect(retry.current, 0);
      retry.discard();
    },
  );
}
