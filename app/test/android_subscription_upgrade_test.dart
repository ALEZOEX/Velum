import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

const _source = 'https://provider.invalid/sub';
const _agent = 'Upgrade-test/1';

class _Http extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Http(this.body);
  final String body;
  final requests = <Uri>[];
  final headers = _Headers();

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests.add(url);
    return _Request(headers, body);
  }

  @override
  void close({bool force = false}) {}
}

class _Headers extends Fake implements HttpHeaders {
  final fields = <String, String>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    fields[name] = value.toString();
  }

  @override
  String? value(String name) => fields[name];
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.headers, this.body);
  @override
  final HttpHeaders headers;
  final String body;
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => _Response(body);
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.body);
  final String body;
  @override
  int get statusCode => HttpStatus.ok;
  @override
  final headers = _Headers();
  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>> sink)? onTimeout,
  }) => Stream.value(utf8.encode(body));
}

// Each host has pairs that differ only by their fragment.
String _link(int i) {
  final host = i.isEven ? '192.0.2.1' : '192.0.2.2';
  final transport = i.isEven ? 'xhttp&host=edge.invalid&path=%2Fstream' : 'tcp';
  return 'vless://00000000-0000-4000-8000-000000000001@$host:443'
      '?security=tls&type=$transport&sni=front${i ~/ 4}.invalid#Node-$i';
}

void main() {
  for (final version in [1, 2]) {
    test(
      'Android v$version expands two saved VLESS rows to 188 on refresh',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'velum-upgrade-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final links = List.generate(188, _link);
        final original = jsonEncode({
          'version': version,
          'subscriptions': [
            {
              'id': 'provider',
              'url': _source,
              'title': 'My list',
              'userAgent': _agent,
              'autoUpdate': true,
              'intervalMinutes': 120,
              'lastUpdated': DateTime.now().toUtc().toIso8601String(),
            },
          ],
          'profiles': [
            for (var i = 0; i < 2; i++)
              {
                'id': 'saved-$i',
                'subscriptionId': 'provider',
                'uri': links[i],
                'favorite': i == 0,
                if (i == 1) ...{'name': 'Personal', 'customName': true},
              },
          ],
          'selected': 1,
        });
        final store = File('${directory.path}/profiles.json');
        await store.writeAsString(original);
        final http = _Http(
          base64.encode(utf8.encode(links.reversed.join('\n'))),
        );
        List<String>? ids;
        await HttpOverrides.runZoned(() async {
          for (final restart in [false, true]) {
            final client = VelumClient.android(
              directory: directory,
              request: (_, _) async => {'state': 'disconnected'},
            );
            try {
              await client.initialize();
              if (!restart) {
                expect(client.profiles.map((p) => p.uri), links.take(2));
                await client.updateSubscription('provider');
              }
              final sub = client.subscriptions.single;
              expect(sub.id, 'provider');
              expect(sub.url, _source);
              expect(sub.title, 'My list');
              expect(sub.autoUpdate, isTrue);
              expect(sub.intervalMinutes, 120);
              expect(sub.userAgent, _agent);
              expect(sub.importFormat, SubscriptionFormat.encodedLinks);
              expect(sub.error, isEmpty);
              final profiles = client.profiles;
              expect(profiles, hasLength(188));
              expect(profiles.map((p) => p.uri), links.reversed);
              expect(
                profiles.map((p) => p.subscriptionId),
                everyElement(sub.id),
              );
              expect(profiles.map((p) => p.sni), [
                for (var i = 187; i >= 0; i--) 'front${i ~/ 4}.invalid',
              ]);
              final current = profiles.map((p) => p.id).toList();
              ids ??= current;
              expect(current.toSet(), hasLength(188));
              expect(current, ids);
              final selected = profiles[client.selected];
              expect(selected.uri, links[1]);
              expect(selected.id, 'saved-1');
              expect(selected.name, 'Personal');
              expect(selected.customName, isTrue);
              final favorite = profiles.where((p) => p.favorite).single;
              expect(favorite.id, 'saved-0');
              expect(favorite.uri, links[0]);
            } finally {
              await client.shutdown();
              client.dispose();
            }
          }
        }, createHttpClient: (_) => http);
        expect(http.requests, [Uri.parse(_source)]);
        expect(http.headers.value(HttpHeaders.userAgentHeader), _agent);
        expect(jsonDecode(await store.readAsString())['version'], 2);
        if (version == 1) {
          final backup = File('${directory.path}/profiles.v1.backup.json');
          expect(await backup.readAsString(), original);
        }
      },
    );
  }
}
