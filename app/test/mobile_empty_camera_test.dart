import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super.android(directory: Directory('unused'), request: request) {
    state = 'disconnected';
  }

  int imports = 0;

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports++;
  }
}

void main() {
  testWidgets('empty Home can reopen QR after cancelling a private profile', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final requests = <String>[];
    final client = _Client((method, body) async {
      requests.add(method);
      return <String, dynamic>{};
    });
    addTearDown(client.dispose);
    const vpn = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(vpn, (call) async {
      calls.add(call.method);
      if (calls.length > 1) return null;
      return 'trojan://hidden-token@private.invalid:443#SecretLabel';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(vpn, null));

    await tester.pumpWidget(MobileApp(client: client));
    await tester.pumpAndSettle();
    final qr = find.byKey(const ValueKey('empty-qr'));
    await tester.ensureVisible(qr);
    await tester.tap(qr);
    await tester.pumpAndSettle();
    expect(calls, ['scanQr']);
    expect(find.text('Добавить сервер?'), findsOneWidget);
    for (final secret in ['hidden-token', 'private.invalid', 'SecretLabel']) {
      expect(find.textContaining(secret, findRichText: true), findsNothing);
    }
    await tester.tap(find.text('Отмена').last);
    await tester.pumpAndSettle();
    expect(find.byType(ArenaImport), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('arena-import-input')))
          .controller!
          .text,
      isEmpty,
    );
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(find.byType(ArenaImport), findsNothing);

    await tester.tap(qr);
    await tester.pumpAndSettle();
    expect(calls, ['scanQr', 'scanQr']);
    expect(find.text('Добавить сервер?'), findsNothing);
    expect(find.byType(ArenaImport), findsOneWidget);
    expect(client.imports, 0);
    expect(client.profiles, isEmpty);
    expect(client.subscriptions, isEmpty);
    expect(requests.where((method) => method != 'status'), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
