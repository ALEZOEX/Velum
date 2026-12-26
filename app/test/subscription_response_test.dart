import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_response.dart';

const _source = 'https://feed.invalid/subscription';
const _newProfile = 'trojan://synthetic@192.0.2.3:443#Replacement';

class _Headers extends Fake implements HttpHeaders {
  _Headers(this.values);
  final Map<String, String> values;

  @override
  String? value(String name) => values[name];

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value.toString();
  }
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(
    super.stream, {
    this.statusCode = 200,
    Map<String, String> fields = const {},
  }) : headers = _Headers(fields);

  @override
  final int statusCode;

  @override
  final _Headers headers;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.response);
  final HttpClientResponse response;

  @override
  final headers = _Headers({});

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => response;
}

class _Client extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Client(HttpClientResponse response) : request = _Request(response);
  final _Request request;
  bool closed = false;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url.toString(), _source);
    return request;
  }

  @override
  void close({bool force = false}) => closed = force;
}

Future<String> _download(_Response response) async {
  final http = _Client(response);
  final result = await fetchSubscriptionResponse(
    http,
    Uri.parse(_source),
    'test',
  );
  expect(http.request.followRedirects, isFalse);
  expect(http.request.headers.value(HttpHeaders.userAgentHeader), 'test');
  return result.body;
}

Iterable<List<int>> _fragments(List<int> bytes) sync* {
  const sizes = [1, 1, 47, 13, 256];
  var offset = 0;
  for (var i = 0; offset < bytes.length; i++) {
    final end = (offset + sizes[i % sizes.length]).clamp(0, bytes.length);
    yield bytes.sublist(offset, end);
    offset = end;
  }
}

void main() {
  test('gzip member boundaries are independent of HTTP chunk sizes', () async {
    final empty = gzip.encode(const []);
    final first = gzip.encode(utf8.encode('a'));
    final second = gzip.encode(List.filled(8192, 98));
    for (final prefix in [empty, first]) {
      final wire = [...prefix, ...second];
      final expected = (identical(prefix, empty) ? '' : 'a') + 'b' * 8192;
      // Include a read ending one byte into the second gzip header.
      for (final n in [
        prefix.length - 1,
        prefix.length,
        prefix.length + 1,
        prefix.length + 2,
        wire.length,
      ]) {
        final stream = Stream.fromIterable([
          wire.sublist(0, n),
          wire.sublist(n),
        ]);
        final body = await _download(
          _Response(stream, fields: const {'content-encoding': 'gzip'}),
        );
        expect(body, expected, reason: 'wire split at $n');
      }
    }
  });

  test('limit covers large responses following an empty gzip member', () async {
    for (final extra in [0, 1]) {
      final bytes = List.filled(maxImportBytes + extra, 97);
      final stream = Stream.value([
        ...gzip.encode(const []),
        ...gzip.encode(bytes),
      ]);
      final result = _download(
        _Response(stream, fields: const {'content-encoding': 'gzip'}),
      );
      if (extra == 0) {
        expect((await result).length, maxImportBytes);
      } else {
        await expectLater(
          result,
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('1 МБ'),
            ),
          ),
        );
      }
    }
  });

  test('chunked UTF-8 feeds strip split BOM and preserve names with or without gzip', () async {
    final names = List.generate(188, (i) => 'Сервер-$i');
    final text = names
        .map((name) => 'trojan://synthetic@192.0.2.3:443#$name')
        .join('\r\n');
    final bytes = utf8.encode('\uFEFF$text');
    for (final compressed in [false, true]) {
      final wire = Stream.fromIterable(
        _fragments(compressed ? gzip.encode(bytes) : bytes),
      );
      final body = await _download(
        _Response(
          wire,
          fields: {
            'transfer-encoding': 'chunked',
            if (compressed) 'content-encoding': 'gzip',
          },
        ),
      );
      expect(body, text);
      final profiles = parseSubscriptionBody(body, subscriptionId: 'feed');
      expect(profiles.map((p) => p.name), names);
    }
  });

  test('chunked grouped feeds keep all names at shared endpoints', () async {
    final names = List.generate(188, (i) => 'Группа-${i ~/ 94}-$i');
    final json = jsonEncode([
      for (var group = 0; group < 2; group++)
        {
          'remarks': 'Group-$group',
          'outbounds': [
            for (final name in names.skip(group * 94).take(94))
              {
                'tag': name,
                'protocol': 'vless',
                'settings': {
                  'address': '192.0.2.1',
                  'port': 443,
                  'id': '00000000-0000-4000-8000-000000000001',
                },
                'streamSettings': {
                  'security': 'tls',
                  'tlsSettings': {'serverName': 'edge.invalid'},
                },
              },
          ],
        },
    ]);
    final links = names
        .map(
          (name) =>
              'trojan://synthetic@192.0.2.1:443#${Uri.encodeComponent(name)}',
        )
        .join('\n');
    for (final text in [json, links]) {
      for (final payload in [text, base64.encode(utf8.encode(text))]) {
        final bytes = utf8.encode(payload);
        final body = await _download(
          _Response(
            Stream.fromIterable([
              for (var i = 0; i < bytes.length; i += 257)
                bytes.sublist(i, i + 257 < bytes.length ? i + 257 : null),
            ]),
            fields: {'content-length': '${bytes.length}'},
          ),
        );
        final profiles = parseSubscriptionBody(body, subscriptionId: 'feed');
        expect(profiles.map((p) => p.name), names);
      }
    }
  });

  test(
    'cancel oversized and redirect responses before waiting for a body',
    () async {
      for (final (code, size, message) in [
        (200, maxImportBytes + 1, '1 МБ'),
        (302, 1, 'HTTP 302'),
      ]) {
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );
        final response = _Response(
          body.stream,
          statusCode: code,
          fields: {
            'content-length': '$size',
            'location': 'https://other.invalid/private',
          },
        );
        await expectLater(
          _download(response),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains(message),
            ),
          ),
        );
        expect(cancelled, isTrue);
        await body.close();
      }
    },
  );

  test(
    'accept 1 MiB after gzip decoding but cancel on the first extra byte',
    () async {
      final links = List.generate(
        maxProfiles,
        (i) => 'trojan://synthetic@192.0.2.3:${1000 + i}#Server-$i',
      );
      final payload = '${links.join('\n')}\n#'.padRight(maxImportBytes, '-');
      final bytes = utf8.encode(payload);
      final headers = {
        'content-encoding': 'gzip',
        'content-length': '${gzip.encode(bytes).length}',
      };
      final body = await _download(
        _Response(Stream.value(gzip.encode(bytes)), fields: headers),
      );
      expect(body.length, maxImportBytes);
      expect(parseSubscriptionBody(body).map((p) => p.uri), links);
      for (final compressed in [false, true]) {
        final stream = StreamController<List<int>>();
        final wire = compressed ? gzip.encode([...bytes, 65]) : null;
        if (wire != null) {
          _fragments(wire).forEach(stream.add);
        } else {
          stream
            ..add(bytes)
            ..add([65]);
        }
        await expectLater(
          _download(
            _Response(
              stream.stream,
              fields: wire == null
                  ? const {}
                  : {
                      'content-encoding': 'gzip',
                      'content-length': '${wire.length}',
                    },
            ),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('1 МБ'),
            ),
          ),
        );
        expect(stream.hasListener, isFalse);
        await stream.close();
      }
    },
  );

  for (final trickle in [false, true]) {
    final kind = trickle ? 'slow but active' : 'idle';
    test('cancel $kind response at the deadline', () async {
      final clock = FakeAsync();
      Object? failure;
      clock.run((clock) {
        final body = StreamController<List<int>>(onCancel: () async {});
        _download(_Response(body.stream)).then<void>(
          (_) => fail('The unfinished response was accepted'),
          onError: (Object error) {
            failure = error;
          },
        );
        if (trickle) {
          for (var i = 0; i < 3; i++) {
            clock.elapse(const Duration(seconds: 9));
            body.add([65]);
          }
        }
        clock.elapse(Duration(seconds: trickle ? 2 : 9));
        expect(failure, isNull);
        expect(body.hasListener, isTrue);
        clock.elapse(const Duration(seconds: 1));
        expect(body.hasListener, isFalse);
        unawaited(body.close());
      });
      // An already-cancelled StreamIterator may return a completed future
      // owned by the outer zone. Let those callbacks run before inspecting it.
      await Future<void>.delayed(Duration.zero);
      clock.flushMicrotasks();
      expect(
        failure,
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('время'),
        ),
      );
      expect(clock.nonPeriodicTimerCount, 0);
    });
  }

  test('failed provider refresh preserves the last good selection and profiles on disk', () async {
    final directory = await Directory.systemTemp.createTemp('velum-response-');
    addTearDown(() => directory.delete(recursive: true));
    VelumClient open() => VelumClient.android(
      directory: directory,
      request: (_, _) async => {'state': 'disconnected'},
    );
    final client = open();
    addTearDown(client.dispose);
    final good = _Client(
      _Response(
        Stream.value(
          utf8.encode(
            'trojan://synthetic@192.0.2.1:443#First\ntrojan://synthetic@192.0.2.2:443#Second',
          ),
        ),
      ),
    );
    await HttpOverrides.runZoned(
      () => client.importText(_source),
      createHttpClient: (_) => good,
    );
    await client.select(1);
    await client.toggleFavorite(1);
    final profiles = client.profiles
        .map((profile) => profile.toJson())
        .toList();
    final source = client.subscriptions.single;

    Stream<List<int>> interrupted() async* {
      yield utf8.encode(_newProfile);
      throw const FormatException('private-provider-data');
    }

    _Response replacement({int status = 200, int? length}) => _Response(
      Stream.value(utf8.encode(_newProfile)),
      statusCode: status,
      fields: {if (length != null) 'content-length': '$length'},
    );

    for (final (response, reason) in [
      (_Response(interrupted()), 'соединение'),
      (replacement(length: maxImportBytes + 1), '1 МБ'),
      (_Response(Stream.value([...utf8.encode(_newProfile), 255])), 'UTF-8'),
      (replacement(length: 256), 'неполный'),
      (
        _Response(
          Stream.value(utf8.encode(_newProfile)),
          fields: {
            'content-length': '${_newProfile.length}',
            'content-range': 'bytes 0-${_newProfile.length - 1}/4096',
          },
        ),
        'неполный',
      ),
      (replacement(status: 206), 'HTTP 206'),
      for (final suffix in ['{}', base64.encode(utf8.encode(_newProfile))])
        (
          _Response(Stream.value(utf8.encode('$_newProfile\n$suffix'))),
          'Некорректная запись 2 из 2',
        ),
      (replacement(status: 307), 'HTTP 307'),
      (replacement(status: 503), 'HTTP 503'),
    ]) {
      final http = _Client(response);
      await expectLater(
        HttpOverrides.runZoned(
          () => client.updateSubscription(source.id),
          createHttpClient: (_) => http,
        ),
        throwsA(
          isA<FormatException>()
              .having((e) => e.message, 'message', contains(reason))
              .having((e) => e.source, 'source', isNull),
        ),
      );
      expect(http.request.followRedirects, isFalse);
      expect(http.closed, isTrue);
      expect(client.updatingSubscriptions, isEmpty);
      expect(client.message, contains(reason));
      expect(client.selected, 1);
      expect(client.profiles.map((p) => p.toJson()), profiles);
      expect(client.subscriptions.single.lastUpdated, source.lastUpdated);
      expect(client.subscriptions.single.importSummary, source.importSummary);
      expect(client.exportBackup(), isNot(contains('private-provider-data')));
    }
    final restarted = open();
    addTearDown(restarted.dispose);
    await restarted.initialize();
    expect(restarted.selected, 1);
    expect(restarted.profiles.map((p) => p.toJson()), profiles);
    expect(restarted.subscriptions.single.lastUpdated, source.lastUpdated);
  });
}
