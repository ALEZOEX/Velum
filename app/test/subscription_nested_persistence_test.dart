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
  final headers = _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(body);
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

const _transports = ['TCP', 'XHTTP'];

String _label(int region, String transport) =>
    'Provider · $transport · 🇯🇵 %2F $region';

Map<String, Object> _group(int region, {bool qualified = false}) => {
  'remarks': 'Provider',
  'name': 'Common',
  'outbounds': [
    for (final transport in _transports)
      {
        'tag': qualified ? _label(region, transport) : transport,
        'remarks': transport,
        'name': '🇯🇵 %2F $region',
        'protocol': 'vless',
        'settings': {
          'address': '192.0.2.1',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {
          'network': transport.toLowerCase(),
          'security': 'tls',
          'tlsSettings': {'serverName': 'front.invalid'},
          if (transport == 'XHTTP')
            'xhttpSettings': {'path': '/edge', 'host': 'edge.invalid'},
        },
      },
  ],
};

void main() {
  test(
    'nested outbound names survive expansion, reversal and rollback on disk',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-nested-');
      addTearDown(() => directory.delete(recursive: true));
      final groups = List.generate(94, _group);
      // Keep the original pair identifiable even without its 93 peers.
      // Bare transport tags alone would match 94 candidates each.
      final pair = jsonEncode(_group(63, qualified: true));
      var body = pair;
      final ids = <String, String>{};

      await HttpOverrides.runZoned(() async {
        Future<void> session(Future<void> Function(VelumClient) run) async {
          final client = VelumClient.android(
            directory: directory,
            request: (_, _) async => {'state': 'disconnected'},
          );
          try {
            await client.initialize();
            await run(client);
          } finally {
            await client.shutdown();
            client.dispose();
          }
        }

        void check(VelumClient client, Iterable<int> regions) {
          final labels = [
            for (final region in regions)
              for (final transport in _transports) _label(region, transport),
          ];
          expect(client.profiles, hasLength(labels.length));
          expect(
            client.profiles.map((p) => p.id).toSet(),
            hasLength(labels.length),
          );
          for (final (i, p) in client.profiles.indexed) {
            final label = labels[i];
            final uri = Uri.parse(p.providerUri);
            expect(Uri.decodeComponent(uri.fragment), label);
            expect(
              uri.queryParameters['type'],
              _transports[i % 2].toLowerCase(),
            );
            expect(p.sni, 'front.invalid');
            expect(p.id, ids.putIfAbsent(label, () => p.id));
            expect(p.favorite, label == _label(63, 'TCP'));
            expect(p.customName, label == _label(63, 'XHTTP'));
            expect(p.name, p.customName ? 'Home' : label);
          }
          expect(client.profiles[client.selected].id, ids[_label(63, 'XHTTP')]);
        }

        final regions = List.generate(94, (i) => i);
        await session((client) async {
          await client.importText(_url);
          await client.select(1);
          await client.rename(1, 'Home');
          await client.toggleFavorite(0);
          check(client, [63]);
          body = jsonEncode(groups);
          await client.updateSubscription(client.subscriptions.single.id);
          check(client, regions);
        });
        await session((client) async {
          check(client, regions);
          body = jsonEncode(groups.reversed.toList());
          await client.updateSubscription(client.subscriptions.single.id);
          check(client, regions.reversed);
        });
        await session((client) async {
          check(client, regions.reversed);
          body = pair;
          final review = await client.previewSubscription(
            client.subscriptions.single,
          );
          expect(review.shrinks, isTrue);
          await review.apply();
          check(client, [63]);
        });
        await session((client) async => check(client, [63]));
      }, createHttpClient: (_) => _Http(body));
    },
  );
}
