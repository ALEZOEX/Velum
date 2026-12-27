import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

void main() {
  for (final received in [188, 2]) {
    testWidgets('explain $received to 2 on a narrow phone', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.reset);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      var saves = 0;
      final review = SubscriptionReview(
        current: 188,
        received: received,
        imported: 2,
        withSni: 2,
        tcp: 2,
        xhttp: 0,
        format: SubscriptionFormat.encodedXray,
        userAgentChanged: false,
        onApply: () async {
          saves++;
        },
      );
      final result = showSubscriptionReview(
        tester.element(find.byType(Scaffold)),
        customAgent: false,
        fetch: (_, _) async => review,
      );
      await tester.pumpAndSettle();

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap(find.byType(TextField));
      expect(tester.testTextInput.isVisible, isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 256);
      await tester.pumpAndSettle();
      await tap(find.text('Проверить'));
      expect(tester.testTextInput.isVisible, isFalse);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(
        find.textContaining('повторяющиеся'),
        findsNWidgets(received == 188 ? 1 : 0),
      );
      expect(
        find.textContaining('Уже в ответе'),
        findsNWidgets(received == 2 ? 1 : 0),
      );
      expect(find.textContaining('Фильтр отображения'), findsOneWidget);
      await tap(find.text('Скопировать сводку проверки'));
      expect(copied, contains('Дубликаты — ${received - 2}'));
      await tap(find.text('Отмена'));
      expect(await result, isFalse);
      await expectLater(review.apply(), throwsFormatException);
      expect(saves, 0);
    });
  }
}
