import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_response.dart';

const _body = 'trojan://synthetic@192.0.2.3:443#Replacement';

class _Headers extends Fake implements HttpHeaders {
  _Headers(this.fields);
  final Map<String, List<String>> fields;

  @override
  List<String>? operator [](String name) => fields[name];

  @override
  String? value(String name) {
    final values = this[name];
    if (values == null) return null;
    if (values.length > 1) {
      throw HttpException('More than one value for header $name');
    }
    return values.single;
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    fields[name] = [value.toString()];
  }
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(this.headers, Stream<List<int>> body) : super(body);

  @override
  final HttpHeaders headers;

  @override
  int get statusCode => HttpStatus.ok;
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
  @override
  bool autoUncompress = true;

  _Client(this.response);
  final _Response response;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _Request(response);
}

Future<({String body, Map<String, String> headers})> _fetch(
  Map<String, List<String>> fields, {
  Stream<List<int>>? body,
}) => fetchSubscriptionResponse(
  _Client(
    _Response(_Headers(fields), body ?? Stream.value(utf8.encode(_body))),
  ),
  Uri.parse('https://feed.invalid/subscription'),
  'test',
);

void main() {
  test('only conflicting optional metadata is discarded', () async {
    const status = 'upload=12; download=24; total=100';
    final result = await _fetch({
      'subscription-userinfo': [status],
      'support-url': ['https://a.invalid', 'https://b.invalid'],
      'profile-web-page-url': ['https://page.invalid', 'https://other.invalid'],
      'profile-title': ['First', 'Second'],
      'announce': ['Notice', 'Notice'],
    });
    expect(result.body, _body);
    expect(result.headers, {
      'subscription-userinfo': status,
      'announce': 'Notice',
    });
  });

  test('conflicting usage values do not hide valid links', () async {
    final result = await _fetch({
      'subscription-userinfo': ['total=100', 'total=200'],
      'support-url': ['https://help.invalid'],
    });
    expect(result.body, _body);
    expect(result.headers, {'support-url': 'https://help.invalid'});
  });

  test('duplicate transport headers cancel the body', () async {
    for (final name in [
      HttpHeaders.contentRangeHeader,
      HttpHeaders.contentLengthHeader,
    ]) {
      var cancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => cancelled = true,
      );
      await expectLater(
        _fetch({
          name: ['${_body.length}', '4096'],
        }, body: body.stream),
        throwsFormatException,
      );
      expect(cancelled, isTrue, reason: name);
      await body.close();
    }
  });
}
