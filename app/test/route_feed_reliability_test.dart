import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_feeds.dart';

const _limit = 1024 * 1024;
final _url = Uri.parse('https://feed.invalid/private-path?token=private-token');

class _Client extends Fake implements HttpClient {
  _Client(FutureOr<HttpClientResponse> Function() respond)
    : request = _Request(respond);

  final _Request request;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => request;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.respond);

  final FutureOr<HttpClientResponse> Function() respond;
  bool aborted = false;

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => respond();

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => aborted = true;
}

class _Headers extends Fake implements HttpHeaders {
  @override
  List<String>? operator [](String name) => null;
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(super.stream, {this.statusCode = 200, this.contentLength = -1});

  @override
  final int statusCode;

  @override
  final int contentLength;

  @override
  final headers = _Headers();

  @override
  final compressionState = HttpClientResponseCompressionState.notCompressed;
}

Matcher _failure(String reason) => throwsA(
  isA<FormatException>()
      .having((e) => e.message, 'message', contains(reason))
      .having((e) => e.source, 'source', isNull)
      .having((e) => e.toString(), 'details', isNot(contains('private'))),
);

void main() {
  for (final (status, size, reason) in [
    (302, -1, 'Перенаправления отключены'),
    (403, -1, 'HTTP 403'),
    (200, _limit + 1, '1 МиБ'),
  ]) {
    test(
      'cancel before waiting for a body on HTTP $status, length $size',
      () async {
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );
        final client = _Client(
          () => _Response(body.stream, statusCode: status, contentLength: size),
        );
        await expectLater(fetchRoutingSource(client, _url), _failure(reason));
        expect(client.request.followRedirects, isFalse);
        expect(cancelled, isTrue);
        await body.close();
      },
    );
  }

  test(
    'accept exactly 1 MiB and stop on the first extra decoded byte',
    () async {
      final bytes = Uint8List(_limit)..fillRange(0, _limit, 65);
      final exact = _Client(
        () => _Response(Stream.value(bytes), contentLength: _limit),
      );
      expect((await fetchRoutingSource(exact, _url)).length, _limit);

      final body = StreamController<List<int>>()
        ..add(bytes)
        ..add([66]);
      final oversized = _Client(
        () => _Response(body.stream, contentLength: 123),
      );
      await expectLater(fetchRoutingSource(oversized, _url), _failure('1 МиБ'));
      expect(body.hasListener, isFalse);
      await body.close();
    },
  );

  test('take a snapshot of reused buffers and report invalid UTF-8', () async {
    Stream<List<int>> reused() async* {
      final buffer = Uint8List.fromList([0xd0]);
      yield buffer;
      buffer[0] = 0xaf;
      yield buffer;
    }

    expect(await readRoutingResponse(200, reused()), 'Я');
    final bad = _Client(() => _Response(Stream.value([255])));
    await expectLater(fetchRoutingSource(bad, _url), _failure('UTF-8'));
  });

  test('redact transport errors, including FormatException sources', () async {
    final error = FormatException('private-token', _url.toString());
    for (final client in [
      _Client(() => throw error),
      _Client(() => _Response(Stream.error(error))),
      _Client(
        () =>
            _Response(Stream.error(HttpException('private-token', uri: _url))),
      ),
    ]) {
      await expectLater(
        fetchRoutingSource(client, _url),
        _failure('соединение'),
      );
    }
  });

  testWidgets('abort a request that never returns headers', (tester) async {
    final pending = Completer<HttpClientResponse>();
    final client = _Client(() => pending.future);
    final result = expectLater(
      fetchRoutingSource(client, _url),
      _failure('время'),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(client.request.aborted, isTrue);
    pending.completeError(HttpException('private-token', uri: _url));
    await result;
  });

  test('body timeout resets on data and cancels an idle stream', () {
    fakeAsync((clock) {
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () async {
          cancelled = true;
        },
      );
      final client = _Client(() => _Response(body.stream));
      Object? failure;
      fetchRoutingSource(client, _url).then<void>(
        (_) => fail('Idle response was accepted'),
        onError: (Object error) {
          failure = error;
        },
      );
      clock.elapse(const Duration(seconds: 3));
      body.add([65]);
      clock.elapse(const Duration(seconds: 7));
      expect(body.hasListener, isTrue);
      expect(failure, isNull);
      clock.elapse(const Duration(seconds: 3));
      clock.flushMicrotasks();
      expect(body.hasListener, isFalse);
      expect(cancelled, isTrue);
      expect(
        failure,
        isA<FormatException>()
            .having((e) => e.message, 'message', contains('время'))
            .having((e) => e.source, 'source', isNull),
      );
      expect(failure.toString(), isNot(contains('private')));
      unawaited(body.close());
      clock.flushMicrotasks();
      expect(clock.nonPeriodicTimerCount, 0);
    });
  });
}
