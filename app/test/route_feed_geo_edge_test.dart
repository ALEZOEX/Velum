import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

import 'happ_clipboard_fixture.dart';

const _policy = RouteProfile('Geo', 'rules', [
  {'type': 'geosite', 'action': 'direct', 'value': 'local'},
  {'type': 'domain', 'action': 'proxy', 'value': 'example.org'},
  {'type': 'geoip', 'action': 'block', 'value': 'ru'},
]);

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused')) {
    settings = {
      ...settings,
      ...const RoutingProfiles(_policy, [
        RouteProfile('Feed', 'global', []),
      ]).patch(),
      'routeFeeds': {'Feed': 'https://feed.invalid/path'},
    };
  }

  @override
  RouteCatalog get routeCatalog => const {
    'geoip': {'ru'},
    'geosite': {'local'},
  };
}

class _Headers extends Fake implements HttpHeaders {
  _Headers(this.range);
  final List<String>? range;

  @override
  List<String>? operator [](String name) =>
      name == HttpHeaders.contentRangeHeader ? range : null;
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(
    String body, {
    this.statusCode = 200,
    List<String>? range,
    int? size,
    this.compressionState = HttpClientResponseCompressionState.notCompressed,
  }) : headers = _Headers(range),
       contentLength = size ?? utf8.encode(body).length,
       super(Stream.value(utf8.encode(body)));

  @override
  final int statusCode, contentLength;
  @override
  final HttpHeaders headers;
  @override
  final HttpClientResponseCompressionState compressionState;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.response);
  final HttpClientResponse response;
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => response;
}

class _Http extends Fake implements HttpClient {
  _Http(_Response response) : request = _Request(response);
  final _Request request;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async => request;
  @override
  void close({bool force = false}) {}
}

void main() {
  late _Client client;
  setUp(() => client = _Client());
  tearDown(() => client.dispose());

  Future<RouteProfile> download(_Response response) => HttpOverrides.runZoned(
    () => client.downloadRouting(Uri.parse(client.routeFeeds['Feed']!)),
    createHttpClient: (_) => _Http(response),
  );

  final body = _policy.export();
  for (final (label, response) in [
    ('206', _Response(body, statusCode: 206)),
    ('200 with range', _Response(body, range: ['bytes 0-5/100'])),
    ('ambiguous range', _Response(body, range: ['', 'bytes 1-3/7'])),
    ('short body', _Response(body, size: utf8.encode(body).length + 1)),
    ('excess bytes', _Response(body, size: 2)),
    ('unknown GeoIP', _Response(body.replaceFirst('"ru"', '"local"'))),
    (
      'duplicate action',
      _Response(
        body.replaceFirst('"block"', r'"block","\u0061ction":"direct"'),
      ),
    ),
    ('manual DNS review', _Response(happClipboardLink())),
    ('activation command', _Response('incy://routing/off')),
  ]) {
    test('reject $label before proposing a route update', () async {
      final before = client.exportBackup();
      await expectLater(download(response), throwsFormatException);
      expect(client.exportBackup(), before);
    });
  }

  test('complete and auto-decoded responses preserve rule order', () async {
    for (final response in [
      _Response(body),
      _Response(body, size: -1),
      _Response(
        body,
        size: 145,
        compressionState: HttpClientResponseCompressionState.decompressed,
      ),
    ]) {
      expect((await download(response)).toJson(), _policy.toJson());
    }
  });
}
