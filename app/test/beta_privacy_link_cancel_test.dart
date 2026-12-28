import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_subscription_link.dart';

void main() {
  testWidgets(
    'Android back discards a revealed draft before closing the link dialog',
    (tester) async {
      const channel = MethodChannel('velum/private_screen');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (_) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const saved = 'https://example.invalid/saved-token';
      const draft = 'https://example.invalid/draft-token';
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected request'),
      )..state = 'disconnected';
      addTearDown(client.dispose);
      final source = Subscription(id: 'a', title: 'Источник', url: saved);
      client.subscriptions.add(source);
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final dialog = showSubscriptionLink(
        tester.element(find.byType(Scaffold)),
        client,
        source,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Изменить ссылку'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), draft);
      await tester.tap(find.byTooltip('Показать'));
      await tester.pumpAndSettle();
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.obscureText, isFalse);
      expect(field.controller!.text, draft);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(field.controller!.text, isEmpty);
      expect(find.text('Ссылка скрыта'), findsOneWidget);
      expect(find.text(saved), findsNothing);
      expect(find.text(draft), findsNothing);
      expect(client.subscriptions.single.url, saved);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await dialog;
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
