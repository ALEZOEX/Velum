import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_subscription_link.dart';
import 'package:velum/subscription_review.dart';

const original = Subscription(
  id: 'a',
  title: 'Источник',
  url: 'https://old.invalid/secret',
);
const replacement = 'https://new.invalid:8080/private?token=%2F+key';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected request'),
      ) {
    state = 'disconnected';
    subscriptions.add(original);
  }

  final requests = <String>[];
  int saves = 0;
  bool failCheck = false;
  bool failSave = false;
  Completer<void>? gate;
  late SubscriptionReview result;
  SubscriptionCheck? pending;

  @override
  Future<SubscriptionReview> previewSubscriptionReplacement(
    Subscription source,
    String newUrl, {
    SubscriptionCheck? check,
  }) async {
    expect(source, same(original));
    pending = check;
    requests.add(newUrl);
    await gate?.future;
    if (failCheck) throw FormatException(newUrl);
    return result = SubscriptionReview(
      current: 13,
      received: 5,
      imported: 4,
      withSni: 0,
      tcp: 0,
      xhttp: 0,
      format: SubscriptionFormat.links,
      userAgentChanged: false,
      onApply: () async {
        if (failSave) throw FormatException(newUrl);
        saves++;
        subscriptions.clear();
        notifyListeners();
      },
    );
  }
}

Future<void> tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<_Client> _open(WidgetTester tester) async {
  final client = _Client();
  addTearDown(client.dispose);
  await tester.pumpWidget(const MaterialApp(home: Scaffold()));
  unawaited(
    showSubscriptionLink(
      tester.element(find.byType(Scaffold)),
      client,
      original,
    ),
  );
  await tester.pumpAndSettle();
  await tap(tester, 'Изменить ссылку');
  return client;
}

Future<void> enter(WidgetTester tester, String value) async {
  await tester.enterText(find.byType(TextField), value);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'empty masked editor previews only on request, saves after confirmation',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final client = await _open(tester);
      final field = find.byType(TextField);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      for (final url in [
        'http://new.invalid',
        'https://user:pass@new.invalid',
        original.url,
        'https:///private',
      ]) {
        await enter(tester, url);
        expect(
          tester.widget<FilledButton>(find.byType(FilledButton)).enabled,
          isFalse,
        );
      }
      await enter(tester, replacement);
      expect(client.requests, isEmpty);
      expect(tester.widget<TextField>(field).obscureText, isTrue);
      expect(tester.getSemantics(field).value, isNot(contains('private')));
      expect(find.text('Новый адрес — new.invalid:8080'), findsOneWidget);
      await tester.tap(find.byTooltip('Показать'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).obscureText, isFalse);
      await tap(tester, 'Проверить');
      expect(tester.widget<TextField>(field).obscureText, isTrue);
      expect(client.requests, [replacement]);
      expect(client.saves, 0);
      expect(find.text('Новый адрес — new.invalid:8080'), findsOneWidget);
      expect(find.textContaining('13, после замены — 4'), findsOneWidget);
      expect(find.textContaining('данные провайдера'), findsOneWidget);
      await tap(tester, 'Заменить');
      expect(client.saves, 1);
      expect(client.requests, [replacement]);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets('a changed source clears even a revealed replacement draft', (
    tester,
  ) async {
    final client = await _open(tester);
    await enter(tester, replacement);
    await tester.tap(find.byTooltip('Показать'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.obscureText, isFalse);
    client.subscriptions[0] = original.copyWith();
    client.notifyListeners();
    expect(field.controller!.text, isEmpty);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Копировать ссылку'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('private|token')), findsNothing);
    expect(client.requests, isEmpty);
  });

  for (final action in ['edit', 'cancel', 'background', 'busy']) {
    testWidgets('discard delayed preview on $action', (tester) async {
      final client = await _open(tester);
      client.gate = Completer<void>();
      await enter(tester, replacement);
      await tap(tester, 'Проверить');
      expect(client.pending?.cancelled, isFalse);
      switch (action) {
        case 'edit':
          await enter(tester, '${replacement}2');
          await enter(tester, replacement);
        case 'cancel':
          await tap(tester, 'Отмена');
        case 'background':
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pumpAndSettle();
          await tap(tester, 'Изменить ссылку');
          expect(
            tester.widget<TextField>(find.byType(TextField)).controller!.text,
            isEmpty,
          );
        case 'busy':
          client.busy = true;
          client.notifyListeners();
      }
      expect(client.pending?.cancelled, isTrue);
      client.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Заменить'), findsNothing);
      await expectLater(client.result.apply(), throwsFormatException);
      expect(client.saves, 0);
    });
  }

  testWidgets('active VPN blocks editing and invalidates a completed review', (
    tester,
  ) async {
    final client = await _open(tester);
    await enter(tester, replacement);
    await tap(tester, 'Проверить');
    client.state = 'running';
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Заменить'), findsNothing);
    expect(
      tester
          .widget<TextButton>(
            find.widgetWithText(TextButton, 'Изменить ссылку'),
          )
          .enabled,
      isFalse,
    );
    await expectLater(client.result.apply(), throwsFormatException);
    expect(client.saves, 0);
  });

  testWidgets('edits discard approval and errors never echo provider data', (
    tester,
  ) async {
    final client = await _open(tester);
    await enter(tester, replacement);
    await tap(tester, 'Проверить');
    await enter(tester, '${replacement}2');
    await expectLater(client.result.apply(), throwsFormatException);
    client.failCheck = true;
    await tap(tester, 'Проверить');
    expect(find.text('Не удалось проверить ссылку'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('private|token')), findsNothing);
    client.failCheck = false;
    client.failSave = true;
    await tap(tester, 'Проверить');
    await tap(tester, 'Заменить');
    expect(find.textContaining('Не удалось заменить'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('private|token')), findsNothing);
    expect(find.text('Заменить'), findsNothing);
    expect(client.saves, 0);
  });
}
