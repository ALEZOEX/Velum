import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';
import 'package:velum/mobile_subscription_link.dart';

void main() {
  const channel = MethodChannel('velum/private_clipboard');
  final url =
      'https://Example.invalid/${'secret' * 100}?key=%2f+Ab&key=b#fragment';

  Future<VelumClient> open(WidgetTester tester) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected request'),
    );
    addTearDown(client.dispose);
    client.subscriptions.add(
      Subscription(id: 'a', title: 'Источник', url: url),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      ),
    );
    final link = find.text('Ссылка подписки');
    await tester.ensureVisible(link);
    await tester.pumpAndSettle();
    await tester.tap(link);
    await tester.pumpAndSettle();
    return client;
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final button = find.text(label);
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  void masked() {
    expect(find.textContaining('secret', skipOffstage: false), findsNothing);
    expect(find.bySemanticsLabel(RegExp('secret')), findsNothing);
  }

  test('only HTTPS sources without credentials expose the action', () {
    for (final value in [
      'http://example.invalid',
      'https://user@example.invalid',
      'https:///path',
      'local',
    ]) {
      expect(
        hasSubscriptionLink(Subscription(id: 'a', title: '', url: value)),
        isFalse,
      );
    }
  });

  testWidgets('mask on hide, background, reopen and source replacement', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = await open(tester);
    masked();
    await tap(tester, 'Показать');
    expect(find.text(url), findsOneWidget);
    expect(tester.getSize(find.text(url)).height, greaterThan(160));
    await tap(tester, 'Скрыть');
    masked();
    await tap(tester, 'Показать');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    masked();
    await tap(tester, 'Показать');
    await tap(tester, 'Закрыть');
    await tap(tester, 'Ссылка подписки');
    masked();
    await tap(tester, 'Показать');
    client.subscriptions[0] = const Subscription(
      id: 'a',
      title: 'Источник',
      url: 'https://example.invalid/secret2',
    );
    client.notifyListeners();
    await tester.pumpAndSettle();
    masked();
    expect(find.text('Копировать ссылку'), findsNothing);
  });

  testWidgets('returning from another route never reveals a link or draft', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final copies = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      copies.add(call);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final client = await open(tester);
    client.state = 'disconnected';
    client.notifyListeners();
    await tester.pumpAndSettle();

    Future<void> coverAndReturn() async {
      final context = tester.element(find.byType(AlertDialog));
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(title: Text('Другой экран')),
        ),
      );
      await tester.pumpAndSettle();
      masked();
      // Masking replaces the original dialog, so pop from the covering route.
      Navigator.of(tester.element(find.text('Другой экран'))).pop();
      await tester.pumpAndSettle();
      masked();
      expect(find.text('Ссылка скрыта'), findsOneWidget);
      expect(copies, isEmpty);
    }

    await tap(tester, 'Показать');
    expect(find.text(url), findsOneWidget);
    await coverAndReturn();
    await tap(tester, 'Изменить ссылку');
    await tester.enterText(
      find.byType(TextField),
      'https://new.invalid/secret',
    );
    await tester.tap(find.byTooltip('Показать'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.obscureText, isFalse);
    await coverAndReturn();
    expect(field.controller!.text, isEmpty);
  });

  testWidgets('a replaced source with the same URL requires reopening', (
    tester,
  ) async {
    final client = await open(tester);
    await tap(tester, 'Показать');
    client.subscriptions[0] = client.subscriptions.single.copyWith();
    client.notifyListeners();
    await tester.pumpAndSettle();
    masked();
    expect(find.text('Копировать ссылку'), findsNothing);
    await tap(tester, 'Закрыть');
    await tap(tester, 'Ссылка подписки');
    masked();
    await tap(tester, 'Показать');
    expect(find.text(url), findsOneWidget);
  });

  testWidgets('delayed copy feedback does not survive backgrounding', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final copy = Completer<bool>();
    messenger.setMockMethodCallHandler(channel, (_) => copy.future);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await open(tester);
    await tap(tester, 'Показать');
    await tap(tester, 'Копировать ссылку');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    copy.complete(true);
    await tester.pumpAndSettle();
    masked();
    expect(find.text('Ссылка скопирована'), findsNothing);
    await tap(tester, 'Копировать ссылку');
    expect(find.text('Ссылка скопирована'), findsOneWidget);
  });

  testWidgets('copy original only on request, fail closed on Android', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (calls.length > 1) {
        throw PlatformException(code: 'error', message: url);
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await open(tester);
    expect(calls, isEmpty);
    expect(find.textContaining('буфера обмена'), findsOneWidget);
    await tap(tester, 'Копировать ссылку');
    expect(calls.single.method, 'copy');
    expect(calls.single.arguments, url);
    expect(find.text('Ссылка скопирована'), findsOneWidget);
    masked();
    await tap(tester, 'Копировать ссылку');
    expect(find.text('Не удалось скопировать ссылку'), findsOneWidget);
    masked();
  });
}
