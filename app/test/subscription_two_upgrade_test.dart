import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

const _url = 'https://feed.invalid/list';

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
  final List<String> requests;
  @override
  bool followRedirects = true;
  @override
  final _Headers headers = _Headers();
  @override
  Future<HttpClientResponse> close() async {
    requests.add(headers.agent!);
    return _Response(body);
  }
}

class _Http extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Http(this.body, this.requests);
  final String body;
  final List<String> requests;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    expect(url.toString(), _url);
    return _Request(body, requests);
  }

  @override
  void close({bool force = false}) {}
}

String _link(int i) =>
    'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443'
    '?security=tls&type=${i.isEven ? 'tcp' : 'xhttp'}&sni=host${i % 2}.invalid#Node-$i';

void main() {
  test(
    'Android alpha.5 preview restores 188 rows and keeps active geo rules',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-two-');
      addTearDown(() => directory.delete(recursive: true));
      final store = File('${directory.path}/profiles.json');
      const rules = [
        {'type': 'geosite', 'value': 'epicgames', 'action': 'proxy'},
        {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
      ];
      // alpha.5 persisted the summary without structured counts or filters.
      final original = jsonEncode({
        'version': 2,
        'subscriptions': [
          {
            'id': 'old',
            'url': _url,
            'title': 'Home',
            'userAgent': 'Fixture/5',
            'autoUpdate': false,
            'intervalMinutes': 120,
            'importFormat': 'links',
            'importSummary': 'Импортировано 2 из 2. Пропущено дублей 0.',
          },
        ],
        'profiles': [
          for (var i = 0; i < 2; i++)
            {
              'uri': _link(i),
              'id': 'old-$i',
              'subscriptionId': 'old',
              'favorite': i == 0,
              'customName': i == 1,
              'name': i == 1 ? 'Дом' : 'Node-0',
            },
        ],
        'selected': 1,
        'exclusions': 'local.invalid',
        'settings': {
          'theme': 'dark',
          'mode': 'tun',
          'routeMode': 'rules',
          'routeProfile': 'Игры',
          'rules': rules,
        },
      });
      await store.writeAsString(original);
      final rows = List.generate(188, _link).reversed.toList();
      final requests = <String>[];
      await HttpOverrides.runZoned(() async {
        for (final restart in [false, true]) {
          final client = VelumClient.android(
            directory: directory,
            request: (_, _) async => {'state': 'disconnected'},
          );
          try {
            await client.initialize();
            if (!restart) {
              final source = client.subscriptions.single;
              final review = await client.previewSubscription(source);
              expect(review.current, 2);
              expect(review.received, 188);
              expect(review.imported, 188);
              expect(await store.readAsString(), original);
              expect(client.profiles, hasLength(2));
              expect(client.subscriptions.single, same(source));
              await review.apply();
            }
            expect(client.profiles.map((p) => p.uri), rows);
            expect(client.profiles[client.selected].id, 'old-1');
            expect(client.profiles[client.selected].name, 'Дом');
            expect(client.profiles.where((p) => p.favorite).single.id, 'old-0');
            expect(client.settings['theme'], 'dark');
            expect(client.settings['mode'], 'tun');
            expect(client.settings['routeMode'], 'rules');
            expect(client.settings['routeProfile'], 'Игры');
            expect(client.settings['rules'], rules);
            expect(client.exclusions, 'local.invalid');
            final sub = client.subscriptions.single;
            expect(sub.intervalMinutes, 120);
            expect(sub.importSummary, contains('188 из 188'));
          } finally {
            await client.shutdown();
            client.dispose();
          }
        }
      }, createHttpClient: (_) => _Http(rows.join('\n'), requests));
      expect(requests, ['Fixture/5']);
    },
  );
}
