import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/subscription_response.dart';

import 'fixtures/subscription_http.dart';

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

  @override
  Duration? connectionTimeout;

  @override
  void close({bool force = false}) {}

  _Client(this.response);
  final _Response response;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _Request(response);
}

Future<SubscriptionResponse> _fetch(
  Map<String, List<String>> fields, {
  Stream<List<int>>? body,
}) => fetchSubscriptionResponse(
  _Client(
    _Response(_Headers(fields), body ?? Stream.value(utf8.encode(_body))),
  ),
  Uri.parse('https://feed.invalid/subscription'),
  'test',
);

class _Feed extends SubscriptionHttp {
  _Feed(this.interval, List<String> requests) : super(_body, requests);
  final String interval;

  @override
  Map<String, String> get responseHeaders => {
    'profile-update-interval': interval,
    'auto-connect': 'true',
    'subscription-auto-update': 'true',
  };
}

void main() {
  test(
    'hours suggested on import never enable polling or override local edits',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'velum-source-interval-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) => fail('Unexpected service call'),
      );
      addTearDown(client.dispose);
      final calls = <String>[];
      var hours = '12';
      await HttpOverrides.runZoned(() async {
        await client.importText(subscriptionTestUrl);
        final source = client.subscriptions.single;
        expect(source.intervalMinutes, 720);
        expect(source.autoUpdate, isFalse);
        expect(client.settings['autoConnect'], isNot(true));
        await client.checkSubscriptionUpdates(
          now: source.lastUpdated!.add(const Duration(days: 10)),
        );
        expect(calls, hasLength(1));
        await client.configureSubscription(
          source.id,
          autoUpdate: true,
          intervalMinutes: 45,
        );
        hours = '1';
        await client.updateSubscription(source.id);
        await client.importText(subscriptionTestUrl);
        final review = await client.previewSubscription(
          client.subscriptions.single,
        );
        await review.apply();
        expect(calls, hasLength(4));
        expect(client.subscriptions.single.intervalMinutes, 45);
        expect(client.subscriptions.single.autoUpdate, isTrue);
      }, createHttpClient: (_) => _Feed(hours, calls));
    },
  );

  test('use whole-hour schedules within the existing limit, discard conflicting hints', () async {
    final result = await _fetch({
      'profile-update-interval': ['1', '12'],
    });
    expect(result.headers, isEmpty);
    final directory = await Directory.systemTemp.createTemp(
      'velum-source-interval-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final client = VelumClient(
      directory: directory,
      daemonRequest: (_, _) => fail('Unexpected daemon request'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    for (final (raw, minutes) in [
      ('1', 60),
      ('168', 10080),
      ('169', 360),
      ('-1', 360),
      ('0', 360),
      ('+4', 360),
      ('0xF', 360),
      ('0.5', 360),
      ('24, 24', 360),
      ('999999999999999999999', 360),
    ]) {
      await HttpOverrides.runZoned(
        () => client.importText(subscriptionTestUrl),
        createHttpClient: (_) => _Feed(raw, []),
      );
      final source = client.subscriptions.single;
      expect(source.intervalMinutes, minutes, reason: raw);
      expect(source.autoUpdate, isFalse);
      await client.removeSubscription(source.id);
    }
  });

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
    expect(result.conflictingHeaders, {
      'support-url',
      'profile-web-page-url',
      'profile-title',
    });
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

  test(
    'body comments cannot decide between conflicting HTTP headers',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'velum-preamble-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) => fail('Unexpected service call'),
      );
      addTearDown(client.dispose);
      final headers = _Headers({
        'profile-title': ['North', 'South'],
        'subscription-userinfo': ['total=5', 'total=10'],
        'profile-update-interval': ['1', '12'],
      });
      const text =
          '#profile-title: East\n'
          '#profile-update-interval: 8\n'
          '#subscription-userinfo: total=40\n'
          '#announce: Same offer\n'
          '$_body';
      await HttpOverrides.runZoned(
        () => client.importText(subscriptionTestUrl),
        createHttpClient: (_) =>
            _Client(_Response(headers, Stream.value(utf8.encode(text)))),
      );
      final source = client.subscriptions.single;
      expect(source.title, Uri.parse(subscriptionTestUrl).host);
      expect(source.total, isNull);
      expect(source.intervalMinutes, 360);
      expect(source.announceText, 'Same offer');
      expect(client.profiles, hasLength(1));
    },
  );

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
