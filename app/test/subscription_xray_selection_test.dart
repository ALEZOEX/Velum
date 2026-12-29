import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

Map<String, dynamic> _profile(
  String name,
  String server, {
  bool defaults = false,
}) => {
  'remarks': name,
  'outbounds': [
    {
      'tag': 'proxy',
      'protocol': 'vless',
      'settings': {
        'address': server,
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
      },
      'streamSettings': {
        'network': 'xhttp',
        'security': 'tls',
        'tlsSettings': {'serverName': 'front.invalid'},
        if (defaults) 'xhttpSettings': {'mode': 'auto', 'path': '/'},
      },
    },
  ],
};

void main() {
  for (final android in [true, false]) {
    for (final order in ['first', 'last', 'legacy']) {
      test('Literal percent alias $order (android=$android)', () async {
        final dir = await Directory.systemTemp.createTemp('velum-rename-');
        addTearDown(() => dir.delete(recursive: true));
        final client = android
            ? VelumClient.android(
                directory: dir,
                request: (_, _) => fail('Unexpected platform call'),
              )
            : VelumClient(
                directory: dir,
                daemonRequest: (_, _) => fail('Unexpected daemon call'),
              );
        addTearDown(client.dispose);
        final escaped = _profile('North%201', 'b.invalid');
        final original = _profile('North 1', 'b.invalid', defaults: true);
        var response = jsonEncode([_profile('North 1', 'b.invalid')]);
        await HttpOverrides.runZoned(() async {
          await client.importText(subscriptionTestUrl);
          await client.select(0);
          await client.toggleFavorite(0);
          final old = client.profiles.single;
          response = jsonEncode([
            if (order == 'first') original,
            escaped,
            if (order == 'last') original,
          ]);
          await client.updateSubscription(client.subscriptions.single.id);
          final chosen = client.profiles[client.selected];
          expect(client.profiles.where((p) => p.favorite).single, same(chosen));
          if (order == 'legacy') {
            expect(chosen.id, old.id);
            expect(chosen.name, 'North%201');
          } else {
            expect(client.profiles, hasLength(2));
            expect(chosen.name, 'North 1');
            expect(chosen.uri, isNot(old.uri));
            expect(chosen.uri, contains('mode=auto'));
          }
        }, createHttpClient: (_) => SubscriptionHttp(response));
      });
    }

    test(
      'A lost neighbouring label cannot turn a literal percent into a migration (android=$android)',
      () async {
        final directory = await Directory.systemTemp.createTemp('velum-label-');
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
        var reply = '';
        await HttpOverrides.runZoned(() async {
          final literal = _profile('North%201', 'b.invalid');
          final space = _profile('North 1', 'b.invalid');
          for (final literalAlreadySaved in [false, true]) {
            final url = '$subscriptionTestUrl?case=$literalAlreadySaved';
            reply = jsonEncode([
              space,
              if (literalAlreadySaved)
                _profile('North%201', 'b.invalid', defaults: true)
              else
                _profile('Missing', 'b.invalid'),
            ]);
            await client.importText(url);
            final id = client.subscriptions.last.id;
            final i = client.profiles.indexWhere((p) => p.subscriptionId == id);
            await client.select(i);
            await client.toggleFavorite(i);
            await client.saveSettings({'autoConnect': true});
            final saved = client.profiles[i];
            reply = jsonEncode([
              literal,
              if (literalAlreadySaved)
                _profile('Replacement', 'b.invalid')
              else
                _profile('North 1', 'b.invalid', defaults: true),
            ]);
            await expectLater(
              client.updateSubscription(id),
              throwsFormatException,
            );
            expect(
              client.profiles[client.selected].providerUri,
              saved.providerUri,
            );
            expect(client.profiles[client.selected].favorite, isTrue);
            expect(client.settings['autoConnect'], isTrue);
            expect(
              client.subscriptions.last.error,
              contains('сопоставить выбранный сервер'),
            );
          }
        }, createHttpClient: (_) => SubscriptionHttp(reply));
      },
    );

    test(
      'Changing Xray defaults with new aliases must not redirect the selected server (android=$android)',
      () async {
        final dir = await Directory.systemTemp.createTemp('velum-rename-');
        addTearDown(() => dir.delete(recursive: true));
        final client = android
            ? VelumClient.android(
                directory: dir,
                request: (_, _) => fail('Unexpected platform call'),
              )
            : VelumClient(
                directory: dir,
                daemonRequest: (_, _) => fail('Unexpected daemon call'),
              );
        addTearDown(client.dispose);
        final a = _profile('First', 'a.invalid');
        var response = jsonEncode([a, _profile('Selected', 'b.invalid')]);
        await HttpOverrides.runZoned(() async {
          await client.importText(subscriptionTestUrl);
          expect(client.profiles.map((p) => p.name), ['First', 'Selected']);
          await client.select(1);
          await client.toggleFavorite(1);
          await client.saveSettings({'autoConnect': true});
          final source = client.subscriptions.single;
          response = jsonEncode([
            a,
            _profile('Alias', 'b.invalid', defaults: true),
            _profile('Selected', 'b.invalid', defaults: true),
          ]);
          await client.updateSubscription(source.id);
          expect(client.profiles, hasLength(3));
          final chosen = client.profiles[client.selected];
          expect(chosen.server, 'b.invalid');
          expect(chosen.name, 'Selected');
          expect(chosen.favorite, isTrue);
          expect(client.profiles.where((p) => p.favorite).single, same(chosen));
          expect(client.settings['autoConnect'], isTrue);
          // Neither spelling now names the selected row. A larger response
          // must not redirect autoconnect to the first, unrelated endpoint.
          response = jsonEncode([
            a,
            _profile('New 1', 'b.invalid'),
            _profile('New 2', 'b.invalid'),
            _profile('New 3', 'b.invalid'),
          ]);
          await expectLater(
            client.updateSubscription(source.id),
            throwsFormatException,
          );
          expect(
            client.profiles[client.selected].providerUri,
            chosen.providerUri,
          );
          expect(client.profiles, hasLength(3));
          expect(
            client.subscriptions.single.error,
            contains('сопоставить выбранный сервер'),
          );
          expect(client.settings['autoConnect'], isTrue);
          final stale = await client.previewSubscription(
            client.subscriptions.single,
          );
          await client.select(0);
          await expectLater(stale.apply(), throwsFormatException);
          expect(client.profiles, hasLength(3));
          expect(client.settings['autoConnect'], isTrue);
          await client.select(client.profiles.indexOf(chosen));
          final review = await client.previewSubscription(
            client.subscriptions.single,
          );
          expect(
            review.removalNotice,
            contains('Автоподключение при запуске отключится'),
          );
          await review.apply();
          expect(client.profiles, hasLength(4));
          expect(client.profiles.where((p) => p.favorite), isEmpty);
          expect(client.settings['autoConnect'], isFalse);
        }, createHttpClient: (_) => SubscriptionHttp(response));
      },
    );
  }
}
