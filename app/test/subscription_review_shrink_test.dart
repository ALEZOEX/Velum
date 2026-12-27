import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

void main() {
  for (final save in [false, true]) {
    final action = save ? 'Сохранить' : 'Отмена';
    testWidgets('188 to 2 warning stays visible at $action', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(theme: arenaTheme(Brightness.dark), home: const Scaffold()),
      );
      var current = 188;
      final result = showSubscriptionReview(
        tester.element(find.byType(Scaffold)),
        customAgent: false,
        fetch: (_, _) async => SubscriptionReview(
          current: current,
          received: 2,
          imported: 2,
          withSni: 2,
          tcp: 2,
          xhttp: 0,
          format: SubscriptionFormat.encodedXray,
          userAgentChanged: true,
          onApply: () async {
            current = 2;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Example/1');
      tester.view.viewInsets = const FakeViewPadding(bottom: 256);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Проверить'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Проверить'));
      await tester.pumpAndSettle();
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(find.text('Сохранить').hitTestable(), findsOneWidget);
      expect(find.text('Отмена').hitTestable(), findsOneWidget);
      final warning = find.textContaining('2 вместо 188');
      expect(warning.hitTestable(at: Alignment.topCenter), findsOneWidget);
      expect(current, 188);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      if (save) {
        expect(current, 188);
        expect(
          find.text('Заменить список серверов?').hitTestable(),
          findsOneWidget,
        );
        expect(
          find.text('Было 188, останется 2.').hitTestable(),
          findsOneWidget,
        );
        expect(find.text('Вернуться').hitTestable(), findsOneWidget);
        await tester.tap(find.text('Заменить список'));
        await tester.pumpAndSettle();
      }
      expect(await result, save);
      expect(current, save ? 2 : 188);
    });
  }
}
