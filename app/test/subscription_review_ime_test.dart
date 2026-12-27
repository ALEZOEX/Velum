import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

void main() {
  for (final save in [false, true]) {
    final action = save ? 'Сохранить' : 'Отмена';
    testWidgets('phone review with an open keyboard: $action', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(theme: arenaTheme(Brightness.dark), home: const Scaffold()),
      );
      var saves = 0;
      final agents = <String?>[];
      final preview = SubscriptionReview(
        current: 200,
        received: 188,
        imported: 188,
        withSni: 188,
        tcp: 180,
        xhttp: 8,
        format: SubscriptionFormat.encodedXray,
        userAgentChanged: true,
        onApply: () async {
          saves++;
        },
      );
      final result = showSubscriptionReview(
        tester.element(find.byType(Scaffold)),
        customAgent: true,
        fetch: (agent, _) async {
          agents.add(agent);
          return preview;
        },
      );
      await tester.pumpAndSettle();

      Future<void> tapAfterScrolling(Finder target) async {
        final scroll = find.byType(SingleChildScrollView);
        final visible = target.hitTestable();
        for (var i = 0; i < 10 && visible.evaluate().isEmpty; i++) {
          await tester.drag(scroll, const Offset(0, -120));
          await tester.pumpAndSettle();
        }
        expect(visible, findsOneWidget);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      final field = find.byType(TextField);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        isEmpty,
      );
      await tapAfterScrolling(field);
      expect(tester.testTextInput.isVisible, isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 256);
      await tester.pumpAndSettle();
      expect(field.hitTestable(), findsOneWidget);
      tester.testTextInput.enterText('Provider/2');
      await tester.pumpAndSettle();
      expect(find.text('Provider/2'), findsOneWidget);
      expect(tester.getBottomLeft(field).dy, lessThanOrEqualTo(568 - 256));
      expect(field.hitTestable(), findsOneWidget);
      expect(agents, isEmpty);

      await tapAfterScrolling(find.text('Проверить'));
      expect(agents, ['Provider/2']);
      expect(tester.testTextInput.isVisible, isFalse);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      final summary = find.textContaining('Ранее — 200 · Получено — 188');
      expect(summary.hitTestable(at: Alignment.topCenter), findsOneWidget);
      expect(find.textContaining('К импорту — 188'), findsOneWidget);
      expect(saves, 0);

      await tapAfterScrolling(find.text(action));
      if (save) {
        expect(saves, 0);
        await tapAfterScrolling(find.text('Заменить список'));
      }
      expect(find.byType(Dialog), findsNothing);
      expect(await result, save);
      expect(agents, ['Provider/2']);
      expect(saves, save ? 1 : 0);
      await expectLater(preview.apply(), throwsFormatException);
    });
  }
}
