import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/vless_copy.dart';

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

Map<String, Object> _group(int i) => {
  'remarks': 'Group-$i',
  'outbounds': [
    for (final transport in ['tcp', 'xhttp'])
      {
        'tag': transport,
        'protocol': 'vless',
        'settings': {
          'address': '192.0.2.1',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {
          'network': transport,
          'security': 'tls',
          'tlsSettings': {'serverName': 'edge-$i.invalid'},
          if (transport == 'xhttp') 'xhttpSettings': {'path': '/stream'},
        },
      },
  ],
};

void main() {
  test(
    'live grouped growth, shrink and replacement isolate a personal SNI copy',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-live-');
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) => fail('A feed refresh must not switch the VPN'),
      );
      addTearDown(client.dispose);
      final groups = List.generate(94, _group);
      var body = jsonEncode(groups.last);
      await HttpOverrides.runZoned(() async {
        await client.importText(_url);
        expect(client.profiles, hasLength(2));
        await client.select(1);
        final active = client.profiles[1];
        final draft = VlessCopy.fromSubscription(active)!;
        final personal = draft.build(
          address: draft.address,
          port: draft.port.toString(),
          sni: 'personal.invalid',
        );
        await client.importText(personal.uri);
        await client.toggleFavorite(2);
        final copy = client.profiles.last.toJson();
        client.state = 'running';
        client.status['activeProfile'] = active.fingerprint;

        body = jsonEncode(groups);
        final source = client.subscriptions.single;
        final review = await client.previewSubscription(source);
        expect(
          (review.current, review.imported, review.withSni),
          (2, 188, 188),
        );
        // Local edits while the preview is open must follow the renamed group.
        await client.toggleFavorite(1);
        await client.rename(1, 'Home');
        await review.apply();
        expect(client.selected, 187);
        final chosen = client.profiles[client.selected];
        expect(chosen.id, active.id);
        expect(chosen.uri, active.uri);
        expect(
          Uri.decodeComponent(Uri.parse(chosen.providerUri).fragment),
          'Group-93 · xhttp',
        );
        expect(chosen.name, 'Home');
        expect(chosen.favorite, isTrue);
        expect(client.activeProfileMismatch, isFalse);
        expect(client.profiles.last.toJson(), copy);

        final before = client.profiles.map((p) => p.toJson()).toList();
        final updated = client.subscriptions.single.lastUpdated;
        body = jsonEncode(groups.first);
        await expectLater(
          client.updateSubscription(source.id),
          throwsFormatException,
        );
        expect(client.profiles.map((p) => p.toJson()), before);
        expect(client.subscriptions.single.lastUpdated, updated);
        expect(client.activeProfileMismatch, isFalse);

        // The count stays at 188 but the provider replaces the active group.
        body = jsonEncode([...groups.take(93), _group(94)]);
        await client.updateSubscription(source.id);
        expect(client.profiles, hasLength(189));
        expect(client.profiles.map((p) => p.id), isNot(contains(active.id)));
        expect(client.profiles.where((p) => p.favorite).single.toJson(), copy);
        expect(client.profiles.last.sni, 'personal.invalid');
        expect(client.running, isTrue);
        expect(client.activeProfile, active.fingerprint);
        expect(client.activeProfileMismatch, isTrue);
      }, createHttpClient: (_) => _Http(body));
    },
  );
}
