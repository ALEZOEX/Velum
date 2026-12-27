import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_logs.dart';
import 'package:velum/client.dart';

void main() {
  testWidgets('Short log dialog keeps filters and output accessible', (
    tester,
  ) async {
    final client = VelumClient();
    addTearDown(client.dispose);
    client.logs.addAll([
      {'level': 'info', 'message': 'ready'},
      {'level': 'error', 'message': 'failed'},
    ]);
    tester.view.physicalSize = const Size(400, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ArenaLogs(client: client)),
      ),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final search = find.byType(TextField);
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    expect(search.hitTestable(), findsOneWidget);
    final errors = find.text('Ошибки');
    await tester.ensureVisible(errors);
    await tester.pumpAndSettle();
    await tester.tap(errors);
    await tester.pumpAndSettle();
    final output = find.byType(SelectableText);
    expect(output.hitTestable(), findsOneWidget);
    expect(tester.widget<SelectableText>(output).data, endsWith('failed'));
    expect(
      tester.widget<SelectableText>(output).data,
      isNot(contains('ready')),
    );
  });
}
