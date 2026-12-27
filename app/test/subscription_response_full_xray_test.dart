import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_response.dart';

class _Headers extends Fake implements HttpHeaders {
  _Headers(this.fields);
  final Map<String, String> fields;

  @override
  String? value(String name) => fields[name];

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    fields[name] = value.toString();
  }
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(super.stream, this.headers);

  @override
  final HttpHeaders headers;

  @override
  int get statusCode => 200;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.response);
  final _Response response;

  @override
  final headers = _Headers({});

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async => response;
}

class _Client extends Fake implements HttpClient {
  _Client(_Response response) : request = _Request(response);
  final _Request request;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => request;
}

Future<String> _fetch(
  Stream<List<int>> stream, {
  bool compressed = false,
  bool full = true,
  int? length,
}) async {
  final headers = _Headers({
    if (compressed) 'content-encoding': 'gzip',
    if (length != null) 'content-length': '$length',
    'profile-title': 'synthetic',
  });
  final http = _Client(_Response(stream, headers));
  final source = Uri.parse('https://feed.invalid/private?format=xray');
  final result = full
      ? await fetchSubscriptionResponse(http, source, 'test', fullXray: true)
      : await fetchSubscriptionResponse(http, source, 'test');
  expect(http.autoUncompress, isFalse);
  expect(http.request.followRedirects, isFalse);
  expect(http.request.headers.value('user-agent'), 'test');
  expect(result.headers, {'profile-title': 'synthetic'});
  return result.body;
}

Matcher _reject(String message) => throwsA(
  isA<FormatException>()
      .having((e) => e.message, 'message', message)
      .having((e) => e.source, 'source', isNull),
);

void main() {
  final tooLarge = _reject('Подписка больше 8 МБ.');
  final incomplete = _reject('Сервер вернул неполный ответ подписки.');

  test('URL alone cannot increase either limit for 188 documents', () async {
    final body = jsonEncode([
      for (var i = 0; i < 188; i++)
        {
          'remarks': 'Сервер $i',
          'outbounds': [
            {'protocol': 'freedom', 'tag': 'direct'},
          ],
          'routing': {
            'rules': [
              {
                'type': 'field',
                'domain': ['example.invalid'],
                'outboundTag': 'direct',
              },
            ],
          },
          'padding': 'a' * 5600,
        },
    ]);
    final data = utf8.encode(body);
    expect(data.length, greaterThan(maxImportBytes));
    for (final compressed in [false, true]) {
      final wire = compressed ? gzip.encode(data) : data;
      await expectLater(
        _fetch(Stream.value(wire), compressed: compressed, full: false),
        _reject('Подписка больше 1 МБ.'),
      );
      expect(await _fetch(Stream.value(wire), compressed: compressed), body);
    }
  });

  test('declared size is checked before waiting for a body', () async {
    final stream = StreamController<List<int>>();
    addTearDown(stream.close);
    await expectLater(
      _fetch(stream.stream, length: maxFullXrayBytes + 1, compressed: true),
      tooLarge,
    );
    expect(stream.hasListener, isFalse);
    await expectLater(
      _fetch(Stream.value([97]), length: maxFullXrayBytes),
      incomplete,
    );
  });

  test('exact UTF-8 byte limit across chunks and gzip members', () async {
    final text = 'я' * (maxFullXrayBytes ~/ 2);
    final data = utf8.encode(text);
    final split = maxImportBytes + 1;
    final first = Uint8List.sublistView(data, 0, split);
    final rest = Uint8List.sublistView(data, split);
    expect(
      await _fetch(Stream.fromIterable([first, rest]), length: data.length),
      text,
    );
    final lead = gzip.encode(first);
    final last = gzip.encode(rest);
    final chunks = [
      [...gzip.encode([]), ...lead, last.first],
      last.sublist(1, last.length - 1),
      [last.last],
    ];
    expect(await _fetch(Stream.fromIterable(chunks), compressed: true), text);

    for (final compressed in [false, true]) {
      final stream = StreamController<List<int>>();
      addTearDown(stream.close);
      final result = _fetch(stream.stream, compressed: compressed);
      if (compressed) {
        stream.add([
          ...lead,
          ...last,
          ...gzip.encode([97]),
        ]);
      } else {
        stream.add(data);
        stream.add([97]);
      }
      // The peer never closes the stream. Cancel as soon as the limit is hit.
      await expectLater(result.timeout(const Duration(seconds: 5)), tooLarge);
      expect(stream.hasListener, isFalse);
    }
  });

  test('a valid large first member never hides a damaged tail', () async {
    final prefix = gzip.encode(utf8.encode('a' * (maxImportBytes + 1)));
    final tail = gzip.encode(utf8.encode('synthetic-secret'));
    for (final broken in [
      tail.sublist(0, 1),
      tail.sublist(0, tail.length - 1),
      [...tail]..[tail.length - 8] ^= 1,
      [...tail]..[tail.length - 4] ^= 1,
    ]) {
      await expectLater(
        _fetch(Stream.value([...prefix, ...broken]), compressed: true),
        incomplete,
      );
    }
    await expectLater(
      _fetch(
        Stream.value([
          ...prefix,
          ...gzip.encode([0xff]),
        ]),
        compressed: true,
      ),
      _reject('Ожидается подписка в UTF-8.'),
    );
  });
}
