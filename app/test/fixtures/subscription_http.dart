import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const subscriptionTestUrl = 'https://feed.invalid/list';

class _Headers extends Fake implements HttpHeaders {
  String? agent;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    if (name == HttpHeaders.userAgentHeader) agent = value.toString();
  }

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
  _Request(this.body, this.requests);
  final String body;
  final List<String>? requests;
  @override
  bool followRedirects = true;
  @override
  final _Headers headers = _Headers();
  @override
  Future<HttpClientResponse> close() async {
    requests?.add(headers.agent!);
    return _Response(body);
  }
}

/// One synthetic provider. Preserve the URL assertion in every refresh test.
class SubscriptionHttp extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  SubscriptionHttp(this.body, [this.requests]);
  final String body;
  final List<String>? requests;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url.toString(), subscriptionTestUrl);
    return _Request(body, requests);
  }

  @override
  void close({bool force = false}) {}
}
