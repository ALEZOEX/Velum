import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/subscription_review_dialog.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

void main() {
  for (final optOut in [false, true]) {
    testWidgets('review then reimport preserves originalOnly=$optOut', (
      tester,
    ) async {
      final directory = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('velum-review-'),
      ))!;
      addTearDown(() => directory.deleteSync(recursive: true));
      // Construct the client's serialized writer in the real I/O zone too.
      final client = (await tester.runAsync(
        () async => VelumClient.android(
          directory: directory,
          request: (_, _) async => {'state': 'disconnected'},
        ),
      ))!;
      addTearDown(client.dispose);
      final calls = <String>[];
      const link = 'trojan://synthetic@edge.invalid:443#Node';
      Future<void> serve(Future<void> Function() action) async {
        await tester.runAsync(
          () => HttpOverrides.runZoned(
            () => action().timeout(const Duration(seconds: 10)),
            createHttpClient: (_) =>
                ExpandedSubscriptionHttp(link, link, calls),
          ),
        );
      }

      Future<void> reimport() =>
          serve(() => client.importText(subscriptionTestUrl));
      await reimport();
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final context = tester.element(find.byType(Scaffold));
      final saved = reviewSubscription(
        context,
        client,
        client.subscriptions.single,
      );
      await tester.pumpAndSettle();
      if (optOut) {
        for (var i = 0; i < 2; i++) {
          await tester.ensureVisible(find.text('Полный список Xray'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Полный список Xray'));
          await tester.pumpAndSettle();
        }
      }

      // Await both the real network fixture and disk write outside fake time.
      for (final label in ['Проверить', 'Сохранить']) {
        final button = tester.widget<ButtonStyleButton>(
          find.ancestor(
            of: find.text(label),
            matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
          ),
        );
        await serve(() async {
          await Function.apply(button.onPressed!, const []);
        });
        await tester.pumpAndSettle();
      }
      expect(find.byType(Dialog), findsNothing);
      await saved;
      expect(client.subscriptions.single.originalOnly, optOut);
      expect(calls, ['compact', 'compact']);
      await reimport();
      expect(client.subscriptions.single.originalOnly, optOut);
      expect(calls, ['compact', 'compact', 'compact']);
    });
  }
}
