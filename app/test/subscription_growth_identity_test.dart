import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

String _link(String transport, String sni, String label) =>
    'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443'
    '?security=tls&type=$transport&sni=$sni.invalid#$label';

void main() {
  for (final reuse in [false, true]) {
    test(
      'live 2 to 188 rename survives restart and refresh (old label reused: $reuse)',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'velum-growth-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final first = _link('tcp', 'north', 'A');
        final active = _link('xhttp', 'south', 'B');
        final renamed = _link('xhttp', 'south', 'Group-B');
        final rows = [
          for (var i = 0; i < 186; i++)
            _link(i.isEven ? 'tcp' : 'xhttp', 'other-$i', 'Node-$i'),
          renamed,
          _link('tcp', 'north', 'Group-A'),
        ];
        var body = '$first\n$active';
        late String chosen;
        late String other;
        await HttpOverrides.runZoned(() async {
          for (final restart in [false, true]) {
            final client = VelumClient.android(
              directory: directory,
              request: (_, _) async => {'state': 'disconnected'},
            );
            try {
              await client.initialize();
              if (!restart) {
                await client.importText(subscriptionTestUrl);
                await client.select(1);
                await client.toggleFavorite(1);
                await client.rename(1, 'Home');
                chosen = client.profiles.last.id;
                other = client.profiles.first.id;
                client.state = 'running';
                client.status['activeProfile'] =
                    client.profiles.last.fingerprint;
                body = rows.join('\n');
                final review = await client.previewSubscription(
                  client.subscriptions.single,
                );
                await review.apply();
                expect(client.activeProfileMismatch, isFalse);
                expect(client.profiles, hasLength(188));
                expect(client.profiles.last.id, other);
              } else {
                // A label can reappear while the renamed row is still present.
                final next = [if (reuse) active, ...rows.reversed];
                body = next.join('\n');
                final sub = client.subscriptions.single;
                if (reuse) {
                  await client.configureSubscription(
                    sub.id,
                    autoUpdate: true,
                    intervalMinutes: 15,
                  );
                  await client.checkSubscriptionUpdates(
                    now: sub.lastUpdated!.add(const Duration(hours: 1)),
                  );
                } else {
                  await client.updateSubscription(sub.id);
                }
                expect(client.profiles.map((p) => p.uri), next);
                expect(
                  client.profiles.map((p) => p.id).toSet(),
                  hasLength(next.length),
                );
                expect(client.profiles[client.selected].uri, renamed);
                expect(
                  client.profiles.singleWhere((p) => p.id == other).uri,
                  rows.last,
                );
              }
              final selected = client.profiles[client.selected];
              expect(selected.id, chosen);
              expect(selected.name, 'Home');
              expect(
                client.profiles.where((p) => p.favorite).single.id,
                chosen,
              );
            } finally {
              await client.shutdown();
              client.dispose();
            }
          }
        }, createHttpClient: (_) => SubscriptionHttp(body));
      },
    );
  }

  test(
    'live auto refresh rejects collisions but accepts a rename back',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-label-');
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) async => {'state': 'disconnected'},
      );
      addTearDown(() async {
        await client.shutdown();
        client.dispose();
      });
      final active = _link('tcp', 'north', 'A');
      final renamed = _link('tcp', 'north', 'Group-A');
      var body = active;
      await HttpOverrides.runZoned(() async {
        await client.importText(subscriptionTestUrl);
        final id = client.subscriptions.single.id;
        await client.configureSubscription(
          id,
          autoUpdate: true,
          intervalMinutes: 15,
        );
        final chosen = client.profiles.single;
        client.state = 'running';
        client.status['activeProfile'] = chosen.fingerprint;
        body = renamed;
        await client.updateSubscription(id);
        final before = client.profiles.single.toJson();
        final last = client.subscriptions.single.lastUpdated!;
        body = '$active\n$renamed';
        await client.checkSubscriptionUpdates(
          now: last.add(const Duration(hours: 1)),
        );
        expect(client.subscriptions.single.error, contains('Отключитесь'));
        expect(client.subscriptions.single.lastUpdated, last);
        expect(client.profiles.single.toJson(), before);
        expect(client.activeProfileMismatch, isFalse);
        body = active;
        await client.checkSubscriptionUpdates(
          now: last.add(const Duration(hours: 2)),
        );
        expect(client.subscriptions.single.error, isEmpty);
        expect(client.profiles.single.toJson(), chosen.toJson());
        expect(client.activeProfileMismatch, isFalse);
      }, createHttpClient: (_) => SubscriptionHttp(body));
    },
  );

  test(
    'backup rejects provider labels that could change the endpoint',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-label-');
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) async => {'state': 'disconnected'},
      );
      addTearDown(client.dispose);
      final link = _link('tcp', 'north', 'A');
      await HttpOverrides.runZoned(
        () => client.importText(subscriptionTestUrl),
        createHttpClient: (_) => SubscriptionHttp(link),
      );
      final before = client.exportBackup();
      final backup = jsonDecode(before) as Map<String, dynamic>;
      for (final suffix in [
        1,
        '&sni=other.invalid',
        '#A\nB',
        '#${'X' * 16384}',
      ]) {
        backup['profiles'][0]['providerSuffix'] = suffix;
        await expectLater(
          client.restoreBackup(jsonEncode(backup)),
          throwsFormatException,
        );
        expect(client.exportBackup(), before);
      }
    },
  );
}
