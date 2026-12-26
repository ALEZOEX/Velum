import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_diagnostics.dart';

void main() {
  testWidgets('large text keeps traffic and copy controls reachable at 320 dp', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async => throw StateError(method),
    )
      ..state = 'running'
      ..status = {
        'error': 'Не удалось определить IP сервера.',
        'uptimeSeconds': 12345,
        'traffic': {
          'source': 'tun',
          'bytes': 12345678901234,
          'downloadRate': 123456789,
          'uploadRate': 987654321,
        },
      };
    addTearDown(client.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.pumpWidget(
      MaterialApp(home: MobileDiagnostics(client: client)),
    );
    final tile = find.byType(ExpansionTile);
    await tester.ensureVisible(tile);
    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pumpAndSettle();
    expect(find.textContaining('12345678901234'), findsOneWidget);
    client.status['uptimeSeconds'] = 12348;
    client.notifyListeners();
    await tester.pump();
    expect(find.text('Замеры за последние 3 с'), findsOneWidget);

    final button = find.bySubtype<FilledButton>();
    await tester.ensureVisible(button);
    expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(copied, contains('Счётчик · VPN-интерфейс'));
    expect(find.text('Сводка скопирована'), findsOneWidget);
  });
}
