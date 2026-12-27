import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

void main() {
  testWidgets(
    'phone: edit a growing preview and confirm only its smaller replacement',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(theme: arenaTheme(Brightness.dark), home: const Scaffold()),
      );
      final applied = <int>[];
      final result = showSubscriptionReview(
        tester.element(find.byType(Scaffold)),
        customAgent: true,
        fetch: (agent, _) async {
          final count = agent == 'Example/1' ? 188 : 2;
          return SubscriptionReview(
            current: 190 - count,
            received: count,
            imported: count,
            withSni: count,
            tcp: count,
            xhttp: 0,
            format: SubscriptionFormat.encodedXray,
            userAgentChanged: true,
            onApply: () async {
              applied.add(count);
            },
          );
        },
      );
      await tester.pumpAndSettle();

      Future<void> tap(Finder target, double delta) async {
        final scroll = find.byType(SingleChildScrollView);
        for (
          var i = 0;
          i < 20 && target.hitTestable().evaluate().isEmpty;
          i++
        ) {
          await tester.drag(scroll, Offset(0, delta));
          await tester.pumpAndSettle();
        }
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      final field = find.byType(TextField);
      for (final (current, count, agent) in [
        (2, 188, 'Example/1'),
        (188, 2, 'Example/2'),
      ]) {
        await tap(field, current == 2 ? -100 : 100);
        expect(tester.testTextInput.isVisible, isTrue);
        tester.view.viewInsets = const FakeViewPadding(bottom: 256);
        await tester.pumpAndSettle();
        expect(field.hitTestable(), findsOneWidget);
        tester.testTextInput.enterText(agent);
        await tester.pumpAndSettle();
        expect(find.text('Сохранить'), findsNothing);
        expect(tester.testTextInput.isVisible, isTrue);
        await tap(find.text('Проверить'), -100);
        expect(tester.testTextInput.isVisible, isFalse);
        final summary = find.textContaining(
          'Ранее — $current · Получено — $count',
        );
        expect(summary.hitTestable(at: Alignment.topCenter), findsOneWidget);
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        expect(applied, isEmpty);
      }
      await tap(find.text('Сохранить'), -100);
      expect(applied, isEmpty);
      await tap(find.text('Заменить список'), -100);
      expect(await result, isTrue);
      expect(applied, [2]);
    },
  );
}
