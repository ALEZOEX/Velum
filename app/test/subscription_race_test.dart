import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

const _url = 'https://feed.invalid/list';
final _rows = List.generate(
  188,
  (i) => 'trojan://synthetic@192.0.2.1:${1000 + i}#Server-$i',
);
final _full = _rows.join('\n');
final _short = _rows.take(2).join('\n');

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
  final Future<String> body;
  @override
  bool followRedirects = true;
  @override
  final headers = _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(await body);
}

class _Http extends Fake implements HttpClient {
  _Http(this.body);
  final Future<String> body;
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

Future<void> _serve(FutureOr<String> body, Future<void> Function() action) =>
    HttpOverrides.runZoned(
      action,
      createHttpClient: (_) => _Http(Future.value(body)),
    );

void main() {
  late Directory directory;
  late VelumClient client;
  late String id;

  VelumClient open() => VelumClient.android(
    directory: directory,
    request: (_, _) async => {'state': 'disconnected'},
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-refresh-');
    addTearDown(() => directory.delete(recursive: true));
    client = open();
    addTearDown(client.dispose);
    await _serve(_full, () => client.importText(_url));
    id = client.subscriptions.single.id;
  });

  test(
    'an old refresh cannot overwrite the same URL after re-import',
    () async {
      final body = Completer<String>();
      final refresh = _serve(body.future, () => client.updateSubscription(id));
      await client.removeSubscription(id);
      await _serve(_full, () => client.importText(_url));
      await client.select(187);
      await client.toggleFavorite(187);
      final selected = client.profiles.last;
      client.state = 'running';
      client.status['activeProfile'] = selected.fingerprint;
      final snapshot = client.subscriptions.single.toJson();
      body.complete(_short);
      await refresh;
      expect(client.profiles, hasLength(188));
      expect(client.activeProfileMismatch, isFalse);
      expect(client.updatingSubscriptions, isEmpty);
      final restarted = open();
      addTearDown(restarted.dispose);
      await restarted.initialize();
      expect(restarted.subscriptions.single.toJson(), snapshot);
      expect(restarted.profiles, hasLength(188));
      expect(
        restarted.profiles[restarted.selected].toJson(),
        selected.toJson(),
      );
    },
  );

  for (final reply in [_short, 'invalid']) {
    test(
      'ignore stale ${reply == _short ? 'data' : 'error'} after a User-Agent change',
      () async {
        final body = Completer<String>();
        final refresh = _serve(
          body.future,
          () => client.updateSubscription(id),
        );
        await client.configureSubscription(id, userAgent: 'Custom');
        final snapshot = client.subscriptions.single.toJson();
        body.complete(reply);
        await refresh;
        expect(client.subscriptions.single.toJson(), snapshot);
        expect(client.profiles, hasLength(188));
        expect(client.message, isEmpty);
      },
    );
  }

  test('re-import does not resurrect a deleted subscription', () async {
    final body = Completer<String>();
    final pending = _serve(body.future, () => client.importText(_url));
    await client.removeSubscription(id);
    body.complete(_short);
    await expectLater(pending, throwsFormatException);
    expect(client.subscriptions, isEmpty);
    expect(client.profiles, isEmpty);
  });

  test(
    'a valid smaller update preserves concurrent edits and selection',
    () async {
      final body = Completer<String>();
      final refresh = _serve(body.future, () => client.updateSubscription(id));
      await client.configureSubscription(id, title: 'Edited');
      await client.select(1);
      final chosen = client.profiles[1].id;
      body.complete(_rows.take(2).toList().reversed.join('\n'));
      await refresh;
      expect(client.profiles, hasLength(2));
      expect(client.profiles[client.selected].id, chosen);
      expect(client.subscriptions.single.title, 'Edited');
    },
  );
}
