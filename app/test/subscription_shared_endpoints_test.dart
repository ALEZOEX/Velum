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

// Adjacent labels share the entire connection. Other pairs differ only in
// one field, so neither the name nor any single transport option is unique.
String _link(int index) {
  final variant = index ~/ 3;
  final security = variant.isEven
      ? 'tls'
      : 'reality&fp=chrome&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
  return 'vless://00000000-0000-4000-8000-00000000000${variant >> 1 & 1}'
      '@192.0.2.${1 + (variant >> 2 & 1)}:443?type=xhttp&security=$security'
      '&sni=s${variant >> 3 & 1}.invalid&host=h${variant >> 4 & 1}.invalid'
      '&path=%2Fedge${variant >> 5 & 1}#Node-${index % 3}';
}

void main() {
  test(
    'Shared endpoints retain 188 identities through refresh and restart',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-shared-');
      addTearDown(() => directory.delete(recursive: true));
      final rows = List.generate(188, _link);
      const chosen = 113;
      final updated = rows.reversed.toList();
      final selected = updated.indexOf(rows[chosen]);
      updated[selected] = '${rows[chosen].split('#').first}#Renamed';
      var body = rows.join('\n');
      late List<String> ids;

      await HttpOverrides.runZoned(() async {
        for (final restart in [false, true]) {
          final client = VelumClient.android(
            directory: directory,
            request: (_, _) async => {'state': 'disconnected'},
          );
          try {
            await client.initialize();
            if (!restart) {
              await client.importText(_url);
              expect(client.profiles.map((p) => p.uri), rows);
              ids = client.profiles.map((p) => p.id).toList();
              expect(ids.toSet(), hasLength(188));
              await client.select(chosen);
              await client.toggleFavorite(chosen);
              await client.rename(chosen, 'Дом');
              body = base64.encode(
                utf8.encode(
                  [...updated, updated[selected], updated.first].join('\n'),
                ),
              );
              await client.updateSubscription(client.subscriptions.single.id);
            }
            expect(client.profiles.map((p) => p.uri), updated);
            expect(client.profiles.map((p) => p.id), ids.reversed);
            expect(client.selected, selected);
            expect(client.profiles[client.selected].name, 'Дом');
            expect(
              client.profiles.where((p) => p.favorite).single.id,
              ids[chosen],
            );
          } finally {
            await client.shutdown();
            client.dispose();
          }
        }
      }, createHttpClient: (_) => _Http(body));
    },
  );
}
