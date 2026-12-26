import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

SubscriptionReview _sample(Future<void> Function() save) => SubscriptionReview(
  current: 5,
  received: 4,
  imported: 3,
  withSni: 1,
  tcp: 2,
  xhttp: 1,
  format: SubscriptionFormat.encodedXray,
  userAgentChanged: true,
  onApply: save,
);

Future<void> _open(
  WidgetTester tester,
  Future<SubscriptionReview> Function(String?) fetch,
  List<bool> results, {
  double scale = 1,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery.withClampedTextScaling(
        minScaleFactor: scale,
        maxScaleFactor: scale,
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final saved = await showSubscriptionReview(
                context,
                fetch: fetch,
                customAgent: true,
              );
              results.add(saved);
            },
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('large text, compact screen and explicit confirmation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final results = <bool>[];
    final requests = <String?>[];
    var saves = 0;
    await _open(
      tester,
      (agent) async {
        requests.add(agent);
        return _sample(() async {
          saves++;
        });
      },
      results,
      scale: 2,
    );
    expect(find.textContaining('HTTPS-запрос'), findsOneWidget);
    expect(find.textContaining('ранее заданный'), findsOneWidget);
    expect(requests, isEmpty);
    expect(find.text('Сохранить'), findsNothing);
    await _tap(tester, 'Проверить');
    expect(requests, [null]);
    expect(saves, 0);
    for (final text in [
      'Ранее — 5',
      'Получено — 4',
      'К импорту — 3',
      'Дубликаты — 1',
      'С SNI — 1',
      'TCP — 2',
      'XHTTP — 1',
      'JSON Xray в Base64',
      'серверов станет меньше',
      'Новый User-Agent',
    ]) {
      expect(find.textContaining(text), findsOneWidget);
    }
    for (final button in [OutlinedButton, FilledButton, TextButton]) {
      expect(
        tester.getSize(find.byType(button).last).height,
        greaterThanOrEqualTo(48),
      );
    }
    await _tap(tester, 'Сохранить');
    expect(saves, 1);
    expect(results, [true]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('validate locally and invalidate edited and cancelled previews', (
    tester,
  ) async {
    final results = <bool>[];
    final requests = <String?>[];
    final previews = <SubscriptionReview>[];
    await _open(tester, (agent) async {
      requests.add(agent);
      final review = _sample(() async => fail('unexpected save'));
      previews.add(review);
      return review;
    }, results);
    final field = find.byType(TextField);
    await tester.enterText(field, 'token=example');
    await _tap(tester, 'Проверить');
    expect(requests, isEmpty);
    expect(find.textContaining('ASCII'), findsOneWidget);
    await tester.enterText(field, '  Test/1  ');
    await _tap(tester, 'Проверить');
    expect(requests, ['Test/1']);
    await tester.enterText(field, 'Test/2');
    await tester.pump();
    expect(find.text('Сохранить'), findsNothing);
    await expectLater(previews.single.apply(), throwsFormatException);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Отмена');
    expect(results, [false]);
    await expectLater(previews.last.apply(), throwsFormatException);
  });

  testWidgets('late response after Back or editing cannot be applied', (
    tester,
  ) async {
    final results = <bool>[];
    var pending = Completer<SubscriptionReview>();
    await _open(tester, (_) => pending.future, results);
    await _tap(tester, 'Проверить');
    await tester.enterText(find.byType(TextField), 'Test/2');
    await tester.enterText(find.byType(TextField), '');
    final edited = _sample(() async => fail('edited'));
    pending.complete(edited);
    await tester.pumpAndSettle();
    expect(find.text('Сохранить'), findsNothing);
    await expectLater(edited.apply(), throwsFormatException);
    pending = Completer<SubscriptionReview>();
    await _tap(tester, 'Проверить');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(results, [false]);
    final lateReview = _sample(() async => fail('late'));
    pending.complete(lateReview);
    await tester.pumpAndSettle();
    await expectLater(lateReview.apply(), throwsFormatException);
  });

  testWidgets('one request and one commit even on double taps and Back', (
    tester,
  ) async {
    final results = <bool>[];
    final save = Completer<void>();
    var requests = 0;
    var saves = 0;
    await _open(tester, (_) async {
      requests++;
      return _sample(() {
        saves++;
        return save.future;
      });
    }, results);
    for (final label in ['Проверить', 'Сохранить']) {
      await tester.pumpAndSettle();
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.tap(target);
    }
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Отмена');
    expect(results, isEmpty);
    expect(requests, 1);
    expect(saves, 1);
    save.complete();
    await tester.pumpAndSettle();
    expect(results, [true]);
  });

  testWidgets('saving closes only its own dialog when covered', (tester) async {
    final results = <bool>[];
    final save = Completer<void>();
    await _open(tester, (_) async => _sample(() => save.future), results);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Сохранить');
    unawaited(
      showDialog<void>(
        context: tester.element(find.byType(TextField)),
        builder: (_) => const Dialog(child: Text('Other')),
      ),
    );
    await tester.pumpAndSettle();
    save.complete();
    await tester.pumpAndSettle();
    expect(results, [true]);
    expect(find.text('Other'), findsOneWidget);
    expect(find.text('Проверить ответ'), findsNothing);
  });

  testWidgets('safe messages only, failed or stale save requires recheck', (
    tester,
  ) async {
    final results = <bool>[];
    var calls = 0;
    await _open(tester, (_) async {
      calls++;
      if (calls == 1) throw StateError('sensitive');
      if (calls == 2) throw const FormatException('Нет серверов', 'sensitive');
      final review = _sample(() async => throw StateError('sensitive'));
      if (calls == 3) review.discard();
      return review;
    }, results);
    await _tap(tester, 'Проверить');
    expect(find.textContaining('Не удалось проверить'), findsOneWidget);
    expect(find.textContaining('sensitive'), findsNothing);
    await _tap(tester, 'Проверить');
    expect(find.text('Нет серверов'), findsOneWidget);
    expect(find.textContaining('sensitive'), findsNothing);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Сохранить');
    expect(find.text('Проверьте ответ подписки ещё раз.'), findsOneWidget);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Сохранить');
    expect(find.textContaining('Не удалось сохранить'), findsOneWidget);
    expect(find.textContaining('sensitive'), findsNothing);
    expect(find.text('Сохранить'), findsNothing);
    expect(results, isEmpty);
  });
}
