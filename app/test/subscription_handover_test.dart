import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

const _url = 'https://feed.invalid/list';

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
  final _Headers headers = _Headers();
  @override
  Future<HttpClientResponse> close() async {
    return _Response(body);
  }
}

class _Http extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Http(this.body);
  final String body;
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

String _row(int i, String label) =>
    'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?'
    'type=tcp&security=tls&sni=edge-$i.invalid#$label';

void main() {
  for (final (scenario, accepted) in [
    ('successful switch', true),
    ('rejected switch', false),
    ('initial connection', true),
  ]) {
    test('renamed feed during Android $scenario', () async {
      final initial = scenario == 'initial connection';
      final directory = await Directory.systemTemp.createTemp('velum-switch-');
      addTearDown(() => directory.delete(recursive: true));
      final sent = <String>[];
      final started = Completer<void>();
      final response = Completer<Map<String, dynamic>>();
      final client = VelumClient.android(
        directory: directory,
        request: (method, body) async {
          if (method == 'status') return response.future;
          expect(method, 'connect');
          sent.add(body!['uri'] as String);
          if (!started.isCompleted) started.complete();
          return response.future;
        },
      );
      addTearDown(client.dispose);
      var body = [_row(0, 'First'), _row(1, 'Second')].join('\n');
      await HttpOverrides.runZoned(() async {
        await client.importText(_url);
        final id = client.subscriptions.single.id;
        await client.toggleFavorite(1);
        final first = client.profiles.first;
        final second = client.profiles.last;
        if (initial) {
          client.state = 'disconnected';
          await client.select(1);
        } else {
          client.state = 'running';
          client.status['activeProfile'] = first.fingerprint;
        }
        final switching = initial
            ? client.reconnect()
            : client.activateProfile(1);
        await started.future;
        body = [for (var i = 187; i >= 0; --i) _row(i, 'Updated-$i')]
            .join('\n');
        await client.updateSubscription(id);
        expect(client.profiles, hasLength(188));
        expect(client.selected, initial ? 186 : 187);
        expect(client.activeProfileMismatch, isFalse);
        final live = accepted ? second : first;
        response.complete({
          'state': 'running',
          'mode': 'tun',
          'activeProfile': live.fingerprint,
        });
        await switching;
        expect(client.activeProfileMismatch, isFalse);
        expect(client.profiles[client.selected].uri, live.uri);
        expect(client.selected, accepted ? 186 : 187);
        expect(client.profiles.where((p) => p.favorite).single.sni, second.sni);
        await client.activateProfile(client.selected);
        expect(sent, [second.uri]);
        await client.updateSubscription(id);
        expect(client.activeProfileMismatch, isFalse);
        expect(
          client.profiles[client.selected].providerUri,
          _row(accepted ? 1 : 0, accepted ? 'Updated-1' : 'Updated-0'),
        );
        expect(client.profiles[accepted ? 187 : 186].providerSuffix, isNull);
      }, createHttpClient: (_) => _Http(body));
    });
  }
}
