import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

import 'fixtures/expanded_subscription_http.dart';

enum _Reply { accepted, acceptedThenOffline, previous, unmarked, rejected }

void main() {
  for (final reply in _Reply.values) {
    test('provider selection after network loss and disconnect: ${reply.name}', () async {
      final path = await Directory.systemTemp.createTemp(
        'velum-provider-retry-',
      );
      addTearDown(() => path.delete(recursive: true));
      const uri = 'trojan://synthetic@s.invalid:443#Shared';
      final fingerprint = const Profile(uri, 'Shared').fingerprint;
      final requests = <(String, String)>[];
      var state = 'disconnected';
      VelumClient open() {
        final client = VelumClient.android(
          directory: path,
          request: (method, body) async {
            if (method == 'forgetSource') return {'forgotten': true};
            if (method == 'disconnect') state = 'disconnected';
            if (method == 'connect') {
              expect(body!['uri'], uri);
              requests.add((
                body['profileSource'] as String,
                body['settings']['routeMode'] as String,
              ));
              // Lose the uplink before the switch reply reaches the UI.
              state = requests.length == 2 ? 'reconnecting' : 'running';
              if (state == 'reconnecting' && reply == _Reply.rejected) {
                throw const FormatException('Switch rejected');
              }
            }
            final retry = state == 'reconnecting';
            final lost = retry && reply == _Reply.acceptedThenOffline;
            return {
              'state': state,
              'mode': 'tun',
              'serviceMode': 'android',
              'error': lost ? 'Нет доступной сети.' : '',
              if (lost && method == 'connect') 'requestCommitted': true,
              if (state != 'disconnected') 'activeProfile': fingerprint,
              if (state != 'disconnected' &&
                  !(retry && reply == _Reply.unmarked))
                'activeSource': retry && reply != _Reply.accepted && !lost
                    ? requests.first.$1
                    : requests.last.$1,
            };
          },
        );
        addTearDown(client.dispose);
        return client;
      }

      var client = open();
      await client.initialize();
      client.pauseAndroidStatusPolling(true);
      for (final url in ['https://feed.invalid/a', 'https://feed.invalid/b']) {
        await HttpOverrides.runZoned(
          () => client.importText(url),
          createHttpClient: (_) =>
              ExpandedSubscriptionHttp(uri, '', [], url: url),
        );
      }
      client.subscriptions[0] = client.subscriptions.first.copyWith(
        suggestedRouting: const RouteProfile('Xray', 'rules', [
          {'type': 'domain', 'action': 'direct', 'value': 'example.org'},
          {'type': 'protocol', 'action': 'proxy', 'value': 'tcp'},
          {'type': 'protocol', 'action': 'proxy', 'value': 'udp'},
        ]),
        replaceSuggestion: true,
      );
      await client.setSubscriptionRouting(
        client.subscriptions.first,
        enabled: true,
      );
      await client.select(0);
      await client.reconnect();
      await client.activateProfile(1);
      expect(client.state, 'reconnecting');
      final expected = reply == _Reply.accepted || reply == _Reply.acceptedThenOffline ? 1 : 0;
      if (reply == _Reply.acceptedThenOffline) {
        expect(client.message, 'Нет доступной сети.');
        expect(client.running, isFalse);
      }
      expect(
        client.isActiveSubscription(client.subscriptions[expected].id),
        isTrue,
      );
      expect(requests.map((r) => r.$2), ['rules', 'global']);
      expect(requests.first.$1, isNot(requests.last.$1));

      // Disconnect before the next status poll can reconcile the UI selection.
      await client.disconnect();
      await client.shutdown();
      client = open();
      await client.initialize();
      await client.reconnect();
      expect(requests, hasLength(3));
      expect(requests.last, requests[expected]);
    });
  }
}
