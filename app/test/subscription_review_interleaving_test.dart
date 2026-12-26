import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

const _a = 'https://provider.invalid/a';
const _b = 'https://provider.invalid/b';
final _rows = List.generate(
  188,
  (i) => 'trojan://synthetic@s$i.invalid:443#N$i',
);
final _two = _rows.take(2).join('\n');
final _full = _rows.reversed.join('\n');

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
  final FutureOr<String> body;
  @override
  bool followRedirects = true;
  @override
  final headers = _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(await body);
}

class _Http extends Fake implements HttpClient {
  _Http(this.reply);
  final FutureOr<String> Function(String) reply;
  @override
  bool autoUncompress = true;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _Request(reply(url.toString()));
  @override
  void close({bool force = false}) {}
}

Future<T> _serve<T>(
  FutureOr<String> Function(String) reply,
  Future<T> Function() action,
) => HttpOverrides.runZoned(action, createHttpClient: (_) => _Http(reply));

void main() {
  late Directory directory;
  late VelumClient client;
  late DateTime due;

  VelumClient open() {
    final instance = VelumClient.android(
      directory: directory,
      request: (_, _) async => {'state': 'disconnected'},
    );
    addTearDown(instance.dispose);
    return instance;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-review-');
    addTearDown(() => directory.delete(recursive: true));
    client = open();
    for (final url in [_b, _a]) {
      await _serve((_) => _two, () => client.importText(url));
      await client.configureSubscription(
        client.subscriptions.last.id,
        autoUpdate: true,
        intervalMinutes: 15,
      );
    }
    due = client.subscriptions.last.lastUpdated!.add(const Duration(hours: 1));
  });

  test(
    'approval while B is pending skips A in the same scheduled pass',
    () async {
      final a = client.subscriptions.last;
      final review = await _serve(
        (_) => _full,
        () => client.previewSubscription(a),
      );
      expect((review.current, review.imported), (2, 188));
      final started = Completer<void>();
      final reply = Completer<String>();
      final requests = <String>[];
      final pending = _serve((url) {
        requests.add(url);
        if (url == _b) started.complete();
        return reply.future;
      }, () => client.checkSubscriptionUpdates(now: due));
      await Future.any([started.future, pending]);
      expect(requests, [_b]);
      await client.select(3);
      await client.toggleFavorite(3);
      await client.rename(3, 'Chosen A');
      final chosen = client.profiles[3].id;
      await review.apply();
      reply.complete(_full);
      await pending;
      expect(requests, [_b]);
      final restored = open();
      await restored.initialize();
      for (final state in [client, restored]) {
        expect(state.profiles, hasLength(376));
        expect(state.selected, 374);
        expect(state.profiles[state.selected].id, chosen);
        expect(state.profiles.singleWhere((p) => p.favorite).name, 'Chosen A');
        expect(state.subscriptions.map((s) => s.error), everyElement(isEmpty));
      }
    },
  );

  test(
    'a skipped A stays due and its next refresh invalidates stale approval',
    () async {
      final a = client.subscriptions.last;
      final started = Completer<void>();
      final reply = Completer<String>();
      final preview = _serve((_) {
        started.complete();
        return reply.future;
      }, () => client.previewSubscription(a, userAgent: 'Review/2'));
      await started.future;
      final requests = <String>[];
      Future<void> check() => _serve((url) {
        requests.add(url);
        return url == _b ? _full : _rows.take(3).toList().reversed.join('\n');
      }, () => client.checkSubscriptionUpdates(now: due));

      await check();
      expect(requests, [_b]);
      reply.complete(_full);
      final review = await preview;
      expect((review.current, review.imported), (2, 188));
      final lastA = client.profiles.length - 1;
      await client.select(lastA);
      await client.toggleFavorite(lastA);
      final chosen = client.profiles[lastA].id;
      await check();
      expect(requests, [_b, _a]);
      await expectLater(review.apply(), throwsFormatException);
      final restored = open();
      await restored.initialize();
      for (final state in [client, restored]) {
        expect(state.profiles, hasLength(191));
        expect(state.profiles[state.selected].id, chosen);
        expect(state.profiles.singleWhere((p) => p.favorite).id, chosen);
        expect(state.subscriptions.last.userAgent, a.userAgent);
      }
    },
  );

  test(
    'a rejected live label collision in B preserves the open review of A',
    () async {
      final b = client.subscriptions.first;
      await client.select(0);
      final active = client.profiles.first;
      client.state = 'running';
      client.status['activeProfile'] = active.fingerprint;
      final renamed = _rows.first.replaceFirst('#N0', '#New');
      await _serve(
        (_) => '$renamed\n${_rows[1]}',
        () => client.updateSubscription(b.id),
      );
      expect(client.profiles.first.providerSuffix, '#New');
      final body = Completer<String>();
      final started = Completer<void>();
      final preview = _serve((_) {
        started.complete();
        return body.future;
      }, () => client.previewSubscription(client.subscriptions.last));
      await started.future;
      final calls = <String>[];
      await _serve((url) {
        calls.add(url);
        return '$_two\n$renamed';
      }, () => client.checkSubscriptionUpdates(now: due));
      body.complete(_full);
      expect(calls, [_b]);
      expect(client.subscriptions.first.error, contains('Отключитесь'));
      expect(client.activeProfileMismatch, isFalse);
      final review = await preview;
      await review.apply();
      expect(client.profiles, hasLength(190));
      expect(client.profiles[client.selected].id, active.id);
    },
  );
}
