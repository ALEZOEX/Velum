import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

SubscriptionReview _preview() => SubscriptionReview(
  current: 5,
  received: 4,
  imported: 3,
  withSni: 1,
  tcp: 2,
  xhttp: 1,
  format: SubscriptionFormat.encodedXray,
  userAgentChanged: true,
  onApply: () async => fail('Unexpected save'),
);

Future<void> _open(
  WidgetTester tester,
  Future<SubscriptionReview> Function(String?) fetch,
  List<bool> results, {
  double scale = 1,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(visualDensity: VisualDensity.compact),
      builder: (context, child) => MediaQuery.withClampedTextScaling(
        minScaleFactor: scale,
        maxScaleFactor: scale,
        child: child!,
      ),
      home: const Scaffold(),
    ),
  );
  showSubscriptionReview(
    tester.element(find.byType(Scaffold)),
    customAgent: true,
    fetch: (agent, _) => fetch(agent),
  ).then(results.add);
  await tester.pumpAndSettle();
}

void main() {
  const platforms = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.linux,
    TargetPlatform.windows,
  });

  testWidgets('Escape after checking discards the preview without Tab', (
    tester,
  ) async {
    final results = <bool>[];
    final preview = _preview();
    await _open(tester, (_) async => preview, results);
    await tester.enterText(find.byType(TextField), 'Test/2');
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    expect(find.text('Сохранить'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(results, [false]);
    expect(find.byType(Dialog), findsNothing);
    await expectLater(preview.apply(), throwsFormatException);
  }, variant: platforms);

  testWidgets('compact controls remain at least 48 dp high', (tester) async {
    await _open(tester, (_) async => _preview(), []);
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    for (final type in [TextField, OutlinedButton, FilledButton, TextButton]) {
      expect(
        tester.getSize(find.byType(type)).height,
        greaterThanOrEqualTo(48),
        reason: type.toString(),
      );
    }
  }, variant: platforms);

  testWidgets('failed check reveals its error and keeps the selected agent', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final response = Completer<SubscriptionReview>();
    await _open(tester, (_) => response.future, [], scale: 2);
    final field = find.byType(TextField);
    await tester.enterText(field, 'Test/2');
    await tester.pumpAndSettle();
    final check = find.text('Проверить');
    await tester.ensureVisible(check);
    await tester.pumpAndSettle();
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(find.text('Проверяем…'), findsOneWidget);
    await tester.ensureVisible(find.text('Проверить ответ'));
    await tester.pumpAndSettle();
    response.completeError(const FormatException('Нет серверов'));
    await tester.pumpAndSettle();
    expect(find.text('Нет серверов').hitTestable(), findsOneWidget);
    expect(find.text('Test/2'), findsOneWidget);
    expect(find.text('Сохранить'), findsNothing);
  });

  testWidgets(
    'large type reveals the start of the response on a small screen',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _open(tester, (_) async => _preview(), [], scale: 2);
      final check = find.text('Проверить');
      await tester.ensureVisible(check);
      await tester.pumpAndSettle();
      await tester.tap(check);
      await tester.pumpAndSettle();
      final result = find.textContaining('Ранее —');
      expect(result.hitTestable(at: Alignment.topCenter), findsOneWidget);
      expect(result.hitTestable(), findsOneWidget);
    },
  );
}
