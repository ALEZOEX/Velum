import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

String _feed({
  bool refreshed = false,
  bool reverse = false,
  String path = '/',
  String? sni,
}) => jsonEncode({
  'remarks': 'Provider Auto',
  'routing': {
    'balancers': [
      {
        'tag': 'pool',
        'selector': ['node-'],
        'strategy': {'type': 'leastPing'},
      },
    ],
  },
  'outbounds': [
    for (final i in List.generate(188, (n) => reverse ? 187 - n : n))
      {
        'tag': refreshed && i == 187 ? 'node-renamed' : 'node-$i',
        'protocol': 'vless',
        'settings': {
          'address': 'edge.invalid',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {
          'network': 'xhttp',
          'security': 'tls',
          'tlsSettings': {
            'serverName': i == 187 && sni != null ? sni : 'name$i.invalid',
          },
          if (refreshed)
            'xhttpSettings': {'mode': 'auto', 'path': i == 187 ? path : '/'},
        },
      },
  ],
});

Future<void> _withAuto(
  bool android,
  Future<void> Function(VelumClient, Future<void> Function(String)) verify,
) async {
  final directory = await Directory.systemTemp.createTemp('velum-renamed-');
  addTearDown(() => directory.delete(recursive: true));
  final client = android
      ? VelumClient.android(
          directory: directory,
          request: (_, _) => fail('Unexpected platform call'),
        )
      : VelumClient(
          directory: directory,
          daemonRequest: (_, _) => fail('Unexpected daemon call'),
        );
  addTearDown(client.dispose);
  var body = _feed();
  await HttpOverrides.runZoned(() async {
    await client.importText(subscriptionTestUrl);
    expect(
      client.providerAutoCandidates(client.subscriptions.single),
      hasLength(188),
    );
    await client.select(187);
    await client.toggleFavorite(187);
    await client.rename(187, 'Home');
    await client.saveSettings({'autoConnect': true});
    expect(client.profiles[client.selected].sni, 'name187.invalid');
    await verify(client, (replacement) async {
      body = replacement;
      await client.updateSubscription(client.subscriptions.single.id);
    });
  }, createHttpClient: (_) => SubscriptionHttp(body));
}

void main() {
  for (final android in [true, false]) {
    for (final live in [false, true]) {
      test(
        'renamed Auto member keeps its unique XHTTP transport (android=$android, live=$live)',
        () async {
          await _withAuto(android, (client, refresh) async {
            final old = client.profiles[client.selected];
            if (live) {
              client.state = 'running';
              client.status['activeProfile'] = old.fingerprint;
            }

            void checkSelection() {
              final group = client.providerAutoCandidates(
                client.subscriptions.single,
              );
              expect(group, hasLength(188));
              final selected = client.profiles[client.selected];
              expect(selected.sni, 'name187.invalid');
              expect(group, contains(selected));
              expect(selected.name, 'Home');
              expect(
                client.profiles.where((p) => p.favorite).single,
                same(selected),
              );
              expect(client.settings['autoConnect'], isTrue);
            }

            await refresh(_feed(refreshed: true));
            checkSelection();
            final first = client.profiles[client.selected];
            if (live) {
              expect(client.activeProfile, old.fingerprint);
              // Android cannot relabel a running session through the provider.
              expect(client.activeProfileMismatch, android);
            }
            if (live && !android) {
              expect(first.uri, old.uri);
            } else {
              expect(first.id, isNot(old.id));
              expect(first.uri, contains('mode=auto'));
            }

            client.state = 'disconnected';
            await refresh(_feed(refreshed: true, reverse: true));
            checkSelection();
            expect(client.selected, 0);
            expect(client.profiles.first.uri, contains('mode=auto'));
            await refresh(_feed());
            checkSelection();
            expect(client.selected, 187);
          });
        },
      );
    }
  }

  for (final changed in ['path', 'sni']) {
    test(
      'a renamed server with changed $changed cannot inherit preferences',
      () async {
        await _withAuto(true, (client, refresh) async {
          await refresh(
            _feed(
              refreshed: true,
              path: changed == 'path' ? '/different' : '/',
              sni: changed == 'sni' ? 'other.invalid' : null,
            ),
          );
          expect(
            client.profiles.where((p) => p.favorite || p.customName),
            isEmpty,
          );
        });
      },
    );
  }
}
