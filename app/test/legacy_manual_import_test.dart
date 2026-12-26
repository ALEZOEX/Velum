import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

class _Feeds extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Feeds(this.feeds);
  final Map<String, String> feeds;
  final requests = <String>[];

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests.add(url.toString());
    return _Request(feeds[url.toString()]!);
  }

  @override
  void close({bool force = false}) {}
}

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  String? value(String name) => null;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.body);
  final String body;
  @override
  final headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => _Response(body);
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

String _link(int i) =>
    'vless://00000000-0000-4000-8000-000000000001@edge${i % 2}.invalid:443'
    '?security=tls&type=tcp&sni=front$i.invalid#Node-$i';

void main() {
  test(
    'Android alpha.5 keeps manual rows separate across feed updates',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-manual-');
      addTearDown(() => directory.delete(recursive: true));
      const urls = ['https://one.invalid/list', 'https://two.invalid/list'];
      final ids = urls.map((url) => 'sub-${stableId(url)}').toList();
      // e281350 used the full URI for subscribed IDs and ignored fragments
      // when deduplicating links within a feed.
      final saved = [
        for (final id in ids)
          for (var i = 0; i < 2; i++)
            {
              'uri': _link(i),
              'name': 'Personal-$id-$i',
              'id': stableId('$id|${_link(i)}'),
              'subscriptionId': id,
              'favorite': i == 0,
              'customName': true,
              'latencyMs': 42,
              'lastChecked': '2025-01-01T00:00:00.000Z',
            },
      ];
      await File('${directory.path}/profiles.json').writeAsString(
        jsonEncode({
          'version': 2,
          'selected': 3,
          'subscriptions': [
            for (var i = 0; i < urls.length; i++)
              {
                'id': ids[i],
                'url': urls[i],
                'title': 'List $i',
                'userAgent': 'Velum/0.2',
                'autoUpdate': false,
                'intervalMinutes': 360,
                'importFormat': 'links',
                'importSummary':
                    'Импортировано 2 из 188. Пропущено дублей 186.',
              },
          ],
          'profiles': saved,
        }),
      );
      final manualRows = List.generate(188, _link);
      final rows = List.generate(
        188,
        (i) => '${_link(i % 2).split('#').first}#Node-$i',
      );
      final http = _Feeds({
        urls.first: rows.reversed.join('\n'),
        urls.last: [_link(1), _link(0), _link(200)].join('\n'),
      });
      await HttpOverrides.runZoned(() async {
        for (final restart in [false, true]) {
          final client = VelumClient.android(
            directory: directory,
            request: (_, _) async => {'state': 'disconnected'},
          );
          try {
            await client.initialize();
            if (!restart) {
              expect(client.profiles, hasLength(4));
              await client.importText(manualRows.join('\n'));
              expect(client.profiles, hasLength(192));
              expect(http.requests, isEmpty);
              await client.updateAllSubscriptions();
            }
            final profiles = client.profiles;
            expect(profiles, hasLength(379));
            expect(client.subscriptions.map((s) => s.id), ids);
            expect(profiles.map((p) => p.id).toSet(), hasLength(379));
            expect(profiles[client.selected].id, saved.last['id']);
            for (final row in saved) {
              final profile = profiles.singleWhere((p) => p.id == row['id']);
              expect(profile.subscriptionId, row['subscriptionId']);
              expect(profile.uri, row['uri']);
              expect(profile.name, row['name']);
              expect(profile.customName, isTrue);
              expect(profile.favorite, row['favorite']);
            }
            final manual = profiles.where((p) => p.subscriptionId == null);
            expect(manual.map((p) => p.uri), manualRows);
            expect(manual.any((p) => p.favorite || p.customName), isFalse);
            final first = profiles.where((p) => p.subscriptionId == ids.first);
            expect(first.map((p) => p.uri), rows.reversed);
            final second = profiles.where((p) => p.subscriptionId == ids.last);
            expect(second.map((p) => p.uri), [_link(1), _link(0), _link(200)]);
          } finally {
            await client.shutdown();
            client.dispose();
          }
        }
      }, createHttpClient: (_) => http);
      expect(http.requests, urls);
    },
  );
}
