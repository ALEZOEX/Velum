import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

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

Map<String, Object> _group(
  int i, {
  bool shared = true,
  String? tcpTag,
  String xhttpTag = 'XHTTP',
}) => {
  i.isEven ? 'remarks' : 'name': 'Узел-$i',
  'outbounds': [
    for (final transport in ['tcp', 'xhttp'])
      {
        'tag': transport == 'tcp' ? tcpTag ?? 'TCP' : xhttpTag,
        'protocol': 'vless',
        'settings': {
          'address': shared ? '192.0.2.1' : '192.0.2.${i + 1}',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {
          'network': transport,
          'security': 'tls',
          'tlsSettings': {'serverName': 'edge.invalid'},
          if (transport == 'xhttp') 'xhttpSettings': {'path': '/stream'},
        },
      },
  ],
};

void main() {
  test('JSON Lines qualify repeated tags across the entire feed', () {
    const tag = 'XHTTP %2F + 東京';
    final groups = [
      for (var i = 0; i < 94; i++)
        _group(i, xhttpTag: tag)
          ..[i.isEven ? 'remarks' : 'name'] = 'Узел $i 10%',
    ];
    final expected = [
      for (var i = 0; i < 94; i++) ...[
        'Узел $i 10% · TCP',
        'Узел $i 10% · $tag',
      ],
    ];
    final lines = groups.map(jsonEncode).join('\r\n');
    final flat = parseSubscription(jsonEncode(groups), subscriptionId: 'test');
    expect(flat.profiles.map((p) => p.name), expected);
    expect(flat.profiles.map((p) => p.id).toSet(), hasLength(188));
    for (final (body, received) in [
      (lines, 188),
      (base64.encode(utf8.encode(lines)), 188),
      ('$lines\n${jsonEncode(groups.first)}', 190),
    ]) {
      final result = parseSubscription(body, subscriptionId: 'test');
      expect(result.received, received);
      expect(result.profiles.map((p) => p.name), expected);
      expect(result.profiles.map((p) => p.id), flat.profiles.map((p) => p.id));
    }
  });

  test('Generated labels cannot hide literal provider tags', () {
    final groups = [_group(0), _group(1), _group(2, tcpTag: 'Узел-0 · TCP')];
    for (final rows in [groups, groups.reversed.toList()]) {
      final result = parseSubscription(
        jsonEncode(rows),
        subscriptionId: 'test',
      );
      expect(result.profiles, hasLength(6));
      expect(
        result.profiles.map((p) => p.name),
        containsAll(['Узел-0 · TCP', 'Узел-0 · TCP (2)', 'Узел-1 · TCP']),
      );
    }
  });

  for (final shared in [true, false]) {
    test(
      'Grouped TCP and XHTTP refresh with shared endpoints: $shared',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'velum-groups-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final groups = List.generate(94, (i) => _group(i, shared: shared));
        // Start with legacy bare tags, then add groups reusing both tags.
        var body = jsonEncode(groups.first);
        await HttpOverrides.runZoned(() async {
          final client = VelumClient.android(
            directory: directory,
            request: (_, _) async => {'state': 'disconnected'},
          );
          try {
            await client.initialize();
            await client.importText(_url);
            expect(client.profiles.map((p) => p.name), ['TCP', 'XHTTP']);
            await client.select(1);
            await client.toggleFavorite(1);
            final legacy = client.profiles[1].id;
            final source = client.subscriptions.single;
            body = jsonEncode(groups);
            final review = await client.previewSubscription(source);
            expect(review.received, 188);
            expect(review.imported, 188);
            await review.apply();
            if (shared) {
              // A bare tag cannot identify one of 94 equally valid successors.
              expect(client.profiles.where((p) => p.favorite), isEmpty);
              expect(client.profiles.map((p) => p.id), isNot(contains(legacy)));
              await client.select(1);
              await client.toggleFavorite(1);
            } else {
              expect(client.profiles[1].id, legacy);
            }
            expect(client.profiles[1].name, 'Узел-0 · XHTTP');
            expect(client.profiles.last.name, 'Узел-93 · XHTTP');
            final chosen = client.profiles[1].id;
            final ids = {for (final p in client.profiles) p.name: p.id};
            expect(ids.values.toSet(), hasLength(188));
            expect(client.profiles[client.selected].id, chosen);
            expect(client.profiles.where((p) => p.favorite).single.id, chosen);

            // A repeated group is still a duplicate, even if the order changes.
            body = base64.encode(
              utf8.encode(jsonEncode([...groups.reversed, groups.last])),
            );
            await client.updateSubscription(source.id);
            expect(client.profiles, hasLength(188));
            expect({for (final p in client.profiles) p.name: p.id}, ids);
            expect(client.profiles[client.selected].id, chosen);
            expect(client.profiles.where((p) => p.favorite).single.id, chosen);
          } finally {
            await client.shutdown();
            client.dispose();
          }
        }, createHttpClient: (_) => _Http(body));
      },
    );
  }
}
