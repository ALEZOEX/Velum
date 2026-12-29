import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

SubscriptionReview _sample(
  Future<void> Function() save, {
  int current = 5,
  String notice = '',
}) => SubscriptionReview(
  current: current,
  received: 4,
  imported: 3,
  withSni: 1,
  tcp: 2,
  xhttp: 1,
  format: SubscriptionFormat.encodedXray,
  userAgentChanged: true,
  removalNotice: notice,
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
                fetch: (agent, _) => fetch(agent),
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
    expect(
      find.text(
        'Запрос уйдёт провайдеру по HTTPS. До сохранения список не изменится.',
      ),
      findsOneWidget,
    );
    expect(
      find.text('Пустое поле сохранит ваш прежний User-Agent.'),
      findsOneWidget,
    );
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
    await _tap(tester, 'Заменить список');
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
    for (final label in ['Проверить', 'Сохранить', 'Заменить список']) {
      await tester.pumpAndSettle();
      expect(saves, 0);
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      final position = tester.getCenter(target);
      await tester.tap(target);
      await tester.tapAt(position);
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

  testWidgets('a second tap landing on the replacement button is ignored', (
    tester,
  ) async {
    final results = <bool>[];
    await _open(
      tester,
      (_) async => _sample(() async => fail('early')),
      results,
    );
    await _tap(tester, 'Проверить');
    final save = find.text('Сохранить');
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('Заменить список'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await _tap(tester, 'Вернуться');
    await _tap(tester, 'Отмена');
    expect(results, [false]);
  });

  testWidgets('a growing list can still invalidate a selected server', (
    tester,
  ) async {
    const warning =
        'Выберите сервер заново. Автоподключение при запуске отключится.';
    final results = <bool>[];
    await _open(
      tester,
      (_) async => _sample(
        () async => fail('Unexpected save'),
        current: 2,
        notice: warning,
      ),
      results,
    );
    await _tap(tester, 'Проверить');
    expect(find.text(warning), findsOneWidget);
    await _tap(tester, 'Отмена');
    expect(results, [false]);
  });

  testWidgets('equal and growing lists still save immediately', (tester) async {
    for (final current in [3, 2]) {
      final results = <bool>[];
      await _open(
        tester,
        (_) async => _sample(() async {}, current: current),
        results,
      );
      await _tap(tester, 'Проверить');
      await _tap(tester, 'Сохранить');
      expect(results, [true]);
    }
  });

  testWidgets('dismissing confirmation keeps the exact pending preview', (
    tester,
  ) async {
    final results = <bool>[];
    var requests = 0;
    var saves = 0;
    await _open(tester, (_) async {
      requests++;
      return _sample(() async {
        saves++;
      });
    }, results);
    await _tap(tester, 'Проверить');
    for (final dismiss in [
      () => _tap(tester, 'Вернуться'),
      () => tester.binding.handlePopRoute(),
      () => tester.tapAt(const Offset(2, 2)),
    ]) {
      await _tap(tester, 'Сохранить');
      expect(find.text('Было 5, останется 3.'), findsOneWidget);
      await dismiss();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('К импорту — 3'), findsOneWidget);
      expect(results, isEmpty);
      expect(saves, 0);
    }
    await _tap(tester, 'Сохранить');
    await _tap(tester, 'Заменить список');
    expect(results, [true]);
    expect(requests, 1);
    expect(saves, 1);
  });

  testWidgets('a detached preview cannot be approved', (tester) async {
    final results = <bool>[];
    final preview = _sample(() async => fail('detached'));
    await _open(tester, (_) async => preview, results);
    await _tap(tester, 'Проверить');
    final context = tester.element(find.byType(TextField));
    final route = ModalRoute.of(context)!;
    await _tap(tester, 'Сохранить');
    Navigator.of(context).removeRoute(route);
    await tester.pumpAndSettle();
    await _tap(tester, 'Заменить список');
    expect(results, [false]);
    await expectLater(preview.apply(), throwsFormatException);
  });

  testWidgets('saving closes only its own dialog when covered', (tester) async {
    final results = <bool>[];
    final save = Completer<void>();
    await _open(tester, (_) async => _sample(() => save.future), results);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Сохранить');
    await _tap(tester, 'Заменить список');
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

  testWidgets('fetch and save errors never echo authentication data', (
    tester,
  ) async {
    var calls = 0;
    await _open(tester, (_) async {
      if (++calls == 1) {
        throw const FormatException(
          'Подписка вернула HTTP 403. https://example.invalid/?auth=private',
        );
      }
      return _sample(
        () async => throw const FormatException('access_token=private'),
        current: 3,
      );
    }, []);
    await _tap(tester, 'Проверить');
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Сохранить');
    expect(find.textContaining('Не удалось сохранить'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('private')), findsNothing);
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
    await _tap(tester, 'Заменить список');
    expect(find.text('Проверьте ответ подписки ещё раз.'), findsOneWidget);
    await _tap(tester, 'Проверить');
    await _tap(tester, 'Сохранить');
    await _tap(tester, 'Заменить список');
    expect(find.textContaining('Не удалось сохранить'), findsOneWidget);
    expect(find.textContaining('sensitive'), findsNothing);
    expect(find.text('Сохранить'), findsNothing);
    expect(results, isEmpty);
  });
}
