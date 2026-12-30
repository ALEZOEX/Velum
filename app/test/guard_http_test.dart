import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/linux_service.dart';

class _Token extends Fake implements File {
  // Windows probes the shared service token before reading its contents.
  @override
  bool existsSync() => true;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async => 'synthetic';
}

class _Headers extends Fake implements HttpHeaders {
  String? authorization;
  @override
  ContentType? contentType;

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    if (name.toLowerCase() == HttpHeaders.authorizationHeader) {
      authorization = value.toString();
    }
  }
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(this.statusCode)
    : super(Stream.value(utf8.encode('{"state":"selected","filter":"match"}')));

  @override
  final int statusCode;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.code);
  final int code;

  @override
  final _Headers headers = _Headers();

  @override
  bool followRedirects = true;

  Object? payload;

  @override
  void write(Object? object) => payload = jsonDecode(object as String);

  @override
  Future<HttpClientResponse> close() async => _Response(code);
}

class _Http extends Fake implements HttpClient {
  _Http(int code) : request = _Request(code);
  final _Request request;
  (String, String)? sent;

  @override
  Duration? connectionTimeout;

  @override
  String Function(Uri)? findProxy;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    sent = (method, url.path);
    return request;
  }

  @override
  void close({bool force = false}) {}
}

class _Client extends VelumClient {
  @override
  bool get supportsGuardJournal => true;
}

void main() {
  test('plan sends only the selected URI and TUN settings to the authenticated API', () async {
    if (!Platform.isLinux) return;
    final client = _Client()
      ..state = 'disconnected'
      ..status = {'linuxKillSwitchVersion': 1, 'tunAllowed': true}
      ..settings['mode'] = 'tun'
      ..profiles.add(const Profile('synthetic-uri', 'Server'));
    addTearDown(client.dispose);
    final http = _Http(500);
    await expectLater(
      IOOverrides.runZoned(
        () => HttpOverrides.runZoned(
          () => client.changeGuard(
            GuardAction.enable,
            (state: GuardJournal.absent, managed: false, generation: null),
            current: () => true,
            confirm: (_) async => fail('Unexpected confirmation'),
          ),
          createHttpClient: (_) => http,
        ),
        createFile: (_) => _Token(),
      ),
      throwsFormatException,
    );
    expect(http.sent, ('POST', '/v1/guard/plan'));
    expect(http.request.headers.authorization, 'Bearer synthetic');
    expect(http.request.headers.contentType, ContentType.json);
    expect(http.request.followRedirects, isFalse);
    expect(http.request.payload, {
      'uri': 'synthetic-uri',
      'settings': {'mode': 'tun'},
    });
    expect(client.state, 'disconnected');
  });

  test(
    'only HTTP 200 can verify a filter and errors never set VPN state',
    () async {
      final client = _Client();
      addTearDown(client.dispose);
      final state = client.state;
      for (final code in [302, 401, 404, 500, 200]) {
        final http = _Http(code);
        final result = await IOOverrides.runZoned(
          () => HttpOverrides.runZoned(
            () => client.verifyGuard(GuardJournal.selected),
            createHttpClient: (_) => http,
          ),
          createFile: (_) => _Token(),
        );
        expect(http.sent, ('GET', '/v1/guard/verify'));
        expect(http.request.headers.authorization, 'Bearer synthetic');
        expect(http.request.followRedirects, isFalse);
        expect(client.state, state);
        expect(
          result,
          code == 200 ? GuardFilter.match : GuardFilter.unavailable,
        );
      }
    },
  );
}
