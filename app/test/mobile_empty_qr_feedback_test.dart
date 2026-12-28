import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      ) {
    state = 'disconnected';
  }

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    profiles.add(Profile(text, 'Example', id: 'local'));
    lastImportSummary = 'Импортировано 1 из 1. Пропущено дублей 0.';
    notifyListeners();
  }
}

void main() {
  testWidgets('QR server import gives feedback on empty Subscriptions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = _Client();
    addTearDown(client.dispose);
    const vpn = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(vpn, (call) async {
      expect(call.method, 'scanQr');
      return 'trojan://synthetic-token@server.invalid:443#Example';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(vpn, null));

    await tester.pumpWidget(MobileApp(client: client));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(NavigationDestination).at(2));
    await tester.pumpAndSettle();
    expect(find.text('Нет подписок'), findsOneWidget);
    final qr = find.byKey(const ValueKey('empty-qr'));
    await tester.ensureVisible(qr);
    await tester.tap(qr);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Добавить').last);
    await tester.pumpAndSettle();

    expect(client.profiles, hasLength(1));
    expect(client.subscriptions, isEmpty);
    expect(find.textContaining('synthetic-token'), findsNothing);
    expect(find.text('Нет подписок'), findsOneWidget);
    expect(
      find.text('Импорт из QR-кода завершён. Откройте «Серверы».'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
