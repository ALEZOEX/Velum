import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_private_screen.dart';
import 'package:velum/mobile_profile_qr.dart';
import 'package:velum/mobile_subscription_link.dart';

void main() {
  final android = TargetPlatformVariant.only(TargetPlatform.android);
  const channel = MethodChannel('velum/private_screen');
  const source = Subscription(
    id: 'a',
    title: 'Подписка',
    url: 'https://test.invalid/synthetic-token',
  );
  final calls = <bool>[];
  late VelumClient client;
  late Future<bool> response;

  Future<BuildContext> home(WidgetTester tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'protect');
      final enabled = call.arguments as bool;
      calls.add(enabled);
      return enabled ? response : true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    calls.clear();
    client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected request'),
    )..state = 'disconnected';
    client.subscriptions.add(source);
    addTearDown(client.dispose);
    response = Future.value(true);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    return tester.element(find.byType(Scaffold));
  }

  testWidgets('only reveal and editing require protection', (tester) async {
    final context = await home(tester);
    final gate = Completer<bool>();
    response = gate.future;
    unawaited(showSubscriptionLink(context, client, source));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(find.text('Показать'));
    await tester.pumpAndSettle();
    expect(calls, [true]);
    expect(find.text(source.url), findsNothing);
    gate.complete(true);
    await tester.pumpAndSettle();
    expect(find.text(source.url), findsOneWidget);
    await tester.tap(find.text('Скрыть'));
    await tester.pumpAndSettle();
    expect(calls, [true, false]);
    await tester.tap(find.text('Изменить ссылку'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'draft');
    expect(calls, [true, false, true]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(calls, [true, false, true, false]);
  }, variant: android);

  testWidgets('overlapping owners and late protection reply', (tester) async {
    await home(tester);
    final gate = Completer<bool>();
    response = gate.future;
    Future<void> mount(int count) => tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            for (var i = 0; i < count; i++)
              mobilePrivateScreen(Text('private $i')),
          ],
        ),
      ),
    );
    await mount(2);
    await mount(1);
    expect(calls, [true]);
    await mount(0);
    expect(calls, [true, false]);
    response = Future.value(false);
    await mount(1);
    gate.complete(true);
    await tester.pumpAndSettle();
    expect(find.textContaining('защитить экран'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await mount(0);
    expect(calls, [true, false, true, false]);
  }, variant: android);

  testWidgets('manual import is protected through the exit transition', (
    tester,
  ) async {
    final context = await home(tester);
    unawaited(showArenaImport(context, client));
    await tester.pumpAndSettle();
    expect(calls, [true]);
    expect(find.byKey(const ValueKey('arena-import-input')), findsOneWidget);
    Navigator.of(context).pop();
    await tester.pump();
    expect(calls, [true]);
    await tester.pumpAndSettle();
    expect(calls, [true, false]);
  }, variant: android);

  testWidgets('QR requires consent and protection, covering it releases both', (
    tester,
  ) async {
    final context = await home(tester);
    const profile = Profile('trojan://synthetic@192.0.2.1:443', 'Test');
    client.profiles.add(profile);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => MobileProfileQr(client: client, profile: profile),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    await tester.tap(find.text('Показать'));
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsOneWidget);
    expect(calls, [true]);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (_) => const AlertDialog(title: Text('Другой экран')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView, skipOffstage: false), findsNothing);
    expect(calls, [true, false]);
  }, variant: android);
}
