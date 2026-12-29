import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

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
  final Map<String, List<String>> body;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    return _Request(body[url.toString()]!.join('\n'));
  }

  @override
  void close({bool force = false}) {}
}

const _a = 'https://provider.invalid/a';
const _b = 'https://provider.invalid/b';

String _row(int i) => 'trojan://synthetic@s$i.invalid:443#Node';

void main() {
  late Directory directory;
  late VelumClient client;
  late Map<String, List<String>> feeds;
  late String a, b;

  Future<void> start() async {
    client = VelumClient.android(
      directory: directory,
      request: (method, _) async => method == 'forgetSource'
          ? {'forgotten': true}
          : {'state': 'disconnected'},
    );
    await client.initialize();
  }

  Future<void> stop() async {
    await client.shutdown();
    client.dispose();
  }

  Future<T> serve<T>(Future<T> Function() action) =>
      HttpOverrides.runZoned(action, createHttpClient: (_) => _Http(feeds));

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-multi-');
    addTearDown(() => directory.delete(recursive: true));
    await start();
    addTearDown(stop);
    // Same provider title and labels, 94 common rows, 124 local copies.
    feeds = {
      _a: List.generate(188, _row),
      _b: List.generate(188, (i) => _row(i + 94)),
    };
    await serve(() async {
      await client.importText(_a);
      await client.importText(_b);
    });
    a = client.subscriptions.first.id;
    b = client.subscriptions.last.id;
    await client.importText(feeds[_a]!.take(124).join('\n'));
    expect(client.profiles.map((p) => p.id).toSet(), hasLength(500));
  });

  test(
    'overlapping feeds keep independent favorites across removal and restart',
    () async {
      int index(String? source) => client.profiles.indexWhere(
        (p) => p.subscriptionId == source && p.uri == _row(100),
      );
      for (final source in [a, b, null]) {
        await client.toggleFavorite(index(source));
        await client.rename(index(source), 'Home');
      }
      await client.select(index(b));
      final selected = client.profiles[client.selected].id;
      final local = client.profiles[index(null)].id;
      void checkSelection() {
        expect(client.profiles[client.selected].id, selected);
        expect(
          client
              .filteredProfiles(
                subscriptionId: b,
                query: 'home',
                favoritesOnly: true,
              )
              .single
              .id,
          selected,
        );
      }

      await serve(() async {
        feeds[_b] = feeds[_b]!.reversed.toList();
        await client.updateSubscription(b);
        await client.removeSubscription(a);
        checkSelection();
        await client.importText(_a);
        await client.importText(_b);
      });
      await stop();
      await start();
      checkSelection();
      expect(client.filteredProfiles(subscriptionId: a), hasLength(188));
      expect(
        client.filteredProfiles(subscriptionId: a, favoritesOnly: true),
        isEmpty,
      );
      expect(
        client
            .filteredProfiles(subscriptionId: b, sort: 'original')
            .map((p) => p.uri),
        feeds[_b],
      );
      await client.removeSubscription(b);
      expect(client.filteredProfiles(favoritesOnly: true).single.id, local);
      expect(client.profiles, hasLength(312));
    },
  );

  test('local duplicates do not need free slots', () async {
    await client.importText(_row(100));
    expect(client.profiles, hasLength(500));
  });

  for (final operation in [
    'refresh',
    'apply',
    'HTTPS reimport',
    'new HTTPS import',
    'local import',
  ]) {
    test(
      'rejected 501st profile during $operation leaves the pending review of B usable',
      () async {
        await serve(() async {
          feeds[_b] = feeds[_b]!.reversed.toList();
          final review = await client.previewSubscription(
            client.subscriptions.last,
          );
          feeds[_a]!.add(_row(500));
          const third = 'https://provider.invalid/c';
          feeds[third] = [_row(500)];
          await expectLater(
            switch (operation) {
              'refresh' => client.updateSubscription(a),
              'apply' => (await client.previewSubscription(
                client.subscriptions.first,
              )).apply(),
              'HTTPS reimport' => client.importText(_a),
              'new HTTPS import' => client.importText(third),
              'local import' => client.importText('${_row(100)}\n${_row(500)}'),
              _ => throw StateError(operation),
            },
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'limit',
                contains('500'),
              ),
            ),
          );
          expect(client.profiles, hasLength(500));
          expect(client.filteredProfiles(subscriptionId: a), hasLength(188));
          expect(client.subscriptions, hasLength(2));
          await review.apply();
          expect(
            client
                .filteredProfiles(subscriptionId: b, sort: 'original')
                .map((p) => p.uri),
            feeds[_b],
          );
        });
      },
    );
  }

  test(
    'changing B settings still invalidates its review at capacity',
    () async {
      final before = feeds[_b]!;
      feeds[_b] = before.reversed.toList();
      final review = await serve(
        () => client.previewSubscription(client.subscriptions.last),
      );
      await client.configureSubscription(b, userAgent: 'Fixture/2');
      await expectLater(review.apply(), throwsFormatException);
      expect(client.subscriptions.last.userAgent, 'Fixture/2');
      expect(
        client
            .filteredProfiles(subscriptionId: b, sort: 'original')
            .map((p) => p.uri),
        before,
      );
    },
  );
}
