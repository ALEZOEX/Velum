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
      const link =
          'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443#Node';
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
        expect(find.text('Автоматически'), findsOneWidget);
        for (final mode in ['Полный список Xray', 'Только исходная ссылка']) {
          await tester.ensureVisible(find.text(mode));
          await tester.pumpAndSettle();
          await tester.tap(find.text(mode));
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
      expect(calls, ['compact', 'full', 'compact', if (!optOut) 'full']);
      await reimport();
      expect(client.subscriptions.single.originalOnly, optOut);
      expect(calls, [
        'compact',
        'full',
        'compact',
        if (!optOut) 'full',
        'compact',
        if (!optOut) 'full',
      ]);
      if (!optOut) return;
      final original = client.subscriptions.single;
      final signed = Subscription(
        id: original.id,
        title: original.title,
        originalOnly: true,
        url: '$subscriptionTestUrl?token=private',
      );
      client.subscriptions[0] = signed;
      final cancelled = reviewSubscription(
        context,
        client,
        signed,
        preferFullXray: true,
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isTrue,
      );
      expect(find.textContaining('подпись ссылки'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      await tester.ensureVisible(find.text('Отмена'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      await cancelled;
      expect(client.subscriptions.single, same(signed));
      expect(calls, hasLength(4));
      client.subscriptions[0] = original;
      final resumed = reviewSubscription(context, client, original);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Только исходная ссылка'),
            )
            .selected,
        isTrue,
      );
      await tester.ensureVisible(find.text('Автоматически'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Автоматически'));
      await tester.pumpAndSettle();
      expect(client.subscriptions.single.originalOnly, isTrue);
      expect(calls, hasLength(4));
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
        expect(client.subscriptions.single.originalOnly, label == 'Проверить');
      }
      await resumed;
      expect(client.subscriptions.single.fullXray, isFalse);
      expect(calls.skip(4), ['compact', 'full']);
    });
  }
}
