import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_subscription_link.dart';

void main() {
  testWidgets('back masks the saved link before releasing screen protection', (
    tester,
  ) async {
    const channel = MethodChannel('velum/private_screen');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <bool>[];
    const clipboard = MethodChannel('velum/private_clipboard');
    var copies = 0;
    messenger.setMockMethodCallHandler(clipboard, (_) async {
      copies++;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(clipboard, null));
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.arguments as bool);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const source = Subscription(
      id: 'a',
      title: 'Test',
      url: 'https://test.invalid/view-token',
    );
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected request'),
    )..subscriptions.add(source);
    addTearDown(client.dispose);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    unawaited(showSubscriptionLink(context, client, source));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final copy = tester
        .widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Копировать ссылку'),
        )
        .onPressed!;
    final show = find.text('Показать');
    final press = await tester.startGesture(tester.getCenter(show));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    copy();
    await press.up();
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(copies, 0);
    expect(find.text('Ссылка скрыта'), findsOneWidget);
    await tester.tap(show);
    await tester.pumpAndSettle();
    expect(find.text(source.url), findsOneWidget);
    expect(calls, [true]);

    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text(source.url, skipOffstage: false), findsNothing);
    expect(find.bySemanticsLabel(RegExp('view-token')), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(calls, [true, false]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
