import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/subscription_privacy.dart'
    show profileFileTooLargeMessage;

import 'fixtures/subscription_http.dart';

void main() {
  test(
    'oversized refresh keeps saved servers and records the local limit',
    () async {
      final directory = await Directory.systemTemp.createTemp('velum-limit-');
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) => fail('Unexpected platform call'),
      );
      addTearDown(() async {
        await client.shutdown();
        client.dispose();
      });
      var body = 'trojan://test@192.0.2.1:443#First';
      await HttpOverrides.runZoned(() async {
        await client.importText(subscriptionTestUrl);
        final original = client.subscriptions.single;
        final server = client.profiles.single.uri;
        final file = File('${directory.path}/profiles.json');
        // Leave space for the error, but not for the additional servers.
        client.settings['padding'] =
            'x' * (4 * 1024 * 1024 - await file.length() - 1024);
        body = [
          body,
          for (var i = 2; i < 32; i++) 'trojan://test@192.0.2.$i:443#New$i',
        ].join('\n');
        await expectLater(
          client.updateSubscription(original.id),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              profileFileTooLargeMessage,
            ),
          ),
        );
        expect(client.profiles.single.uri, server);
        expect(client.subscriptions.single.lastUpdated, original.lastUpdated);
        expect(client.subscriptions.single.error, profileFileTooLargeMessage);
        expect(await file.length(), lessThanOrEqualTo(4 * 1024 * 1024));
      }, createHttpClient: (_) => SubscriptionHttp(body));
    },
  );
}
