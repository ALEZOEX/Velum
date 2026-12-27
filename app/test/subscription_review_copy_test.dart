import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

const _copy = 'Скопировать сводку проверки';

Future<void> _open(
  WidgetTester tester, {
  required Future<void> Function(String) write,
  required Future<void> Function() save,
  int hidden = 0,
}) async {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        await write(call.arguments['text'] as String);
      }
      return null;
    },
  );
  await tester.pumpWidget(const MaterialApp(home: Scaffold()));
  unawaited(
    showSubscriptionReview(
      tester.element(find.byType(Scaffold)),
      customAgent: true,
      fetch: (_, _) async => SubscriptionReview(
        current: 2,
        received: 188,
        imported: 185,
        hidden: hidden,
        withSni: 180,
        tcp: 175,
        xhttp: 10,
        format: SubscriptionFormat.encodedXray,
        userAgentChanged: true,
        onApply: save,
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text(_copy), findsNothing);
  await tester.enterText(find.byType(TextField), 'PrivateAgent/123');
  await tester.pumpAndSettle();
  await _tap(tester, 'Проверить');
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('hidden rows are separate from duplicates in review and copy', (
    tester,
  ) async {
    String? copy;
    await _open(
      tester,
      hidden: 2,
      write: (text) async {
        copy = text;
      },
      save: () async => fail('Unexpected save'),
    );
    const counts = 'К импорту — 185 · Дубликаты — 1\nСкрыто — 2';
    expect(find.textContaining(counts), findsOneWidget);
    await _tap(tester, _copy);
    expect(copy, contains(counts));
  });

  testWidgets('large text: copy only unsaved counts once without applying', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final writes = <String>[];
    final pending = Completer<void>();
    var saves = 0;
    await _open(
      tester,
      write: (text) {
        writes.add(text);
        return pending.future;
      },
      save: () async {
        saves++;
      },
    );
    expect(writes, isEmpty);
    final copy = find.text(_copy);
    expect(
      tester.getSize(find.byType(ElevatedButton)).height,
      greaterThanOrEqualTo(48),
    );
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(writes, [
      'Velum · Проверка подписки без сохранения\n'
          'Ранее — 2 · Получено — 188\n'
          'К импорту — 185 · Дубликаты — 3\n'
          'С SNI — 180\n'
          'TCP — 175 · XHTTP — 10\n'
          'Формат — JSON Xray в Base64',
    ]);
    expect(find.text('Сводка скопирована'), findsNothing);
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('Сводка скопирована'), findsOneWidget);
    expect(saves, 0);
    await _tap(tester, 'Сохранить');
    expect(saves, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'clipboard failure is private and a late retry cannot mark a new preview',
    (tester) async {
      var attempts = 0;
      final pending = Completer<void>();
      await _open(
        tester,
        write: (_) async {
          if (++attempts == 1) throw PlatformException(code: 'private-error');
          await pending.future;
        },
        save: () async => fail('Unexpected save'),
      );
      await _tap(tester, _copy);
      expect(find.text('Не удалось скопировать сводку'), findsOneWidget);
      expect(find.textContaining('private-error'), findsNothing);
      await _tap(tester, _copy);
      expect(attempts, 2);
      await tester.enterText(find.byType(TextField), 'Another/2');
      await tester.pumpAndSettle();
      expect(find.text(_copy), findsNothing);
      await _tap(tester, 'Проверить');
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.text(_copy), findsOneWidget);
      expect(find.text('Сводка скопирована'), findsNothing);
      expect(find.text('Не удалось скопировать сводку'), findsNothing);
      await _tap(tester, 'Отмена');
    },
  );
}
