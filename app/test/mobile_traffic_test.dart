import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_traffic.dart';

void main() {
  testWidgets('traffic trends use observed uptime and reset after gaps', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    Future<void> poll(
      int? time,
      int? down, {
      int bytes = 10000,
      int session = 1,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                MobileTraffic(
                  key: ValueKey(session),
                  appOnly: false,
                  bytes: bytes,
                  uptime: time,
                  downloadRate: down,
                  uploadRate: time,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    final graph = find.textContaining('Замеры за последние');
    await poll(1, 900);
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    await poll(1, 600);
    expect(graph, findsNothing);
    await poll(4, 20);
    expect(find.text('Замеры за последние 3 с'), findsOneWidget);
    expect(find.text('Приём · пик 600 Б/с'), findsOneWidget);
    expect(find.text('Отдача · пик 4 Б/с'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('Приём · пик 600 Б/с.*ниже')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    expect(
      find.bySemanticsLabel(RegExp('Отдача · пик 4 Б/с.*выше')),
      findsOneWidget,
    );

    for (var t = 7; t <= 64; t += 3) {
      await poll(t, 0);
    }
    expect(find.text('Замеры за последние 60 с'), findsOneWidget);
    expect(find.text('Приём · пик 20 Б/с'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(graph, findsNothing);
    expect(find.textContaining('/с'), findsNothing);
    expect(find.textContaining('в сумме · 10000 Б'), findsOneWidget);
    await poll(64, 0);
    expect(find.text('Приём 0 Б/с'), findsOneWidget);
    await poll(67, 10);
    expect(graph, findsOneWidget);
    await poll(72, 50);
    expect(graph, findsNothing);
    await poll(73, null);
    await poll(76, 80);
    expect(graph, findsNothing);
    await poll(79, 10, bytes: 42);
    expect(graph, findsNothing);
    await poll(2, 20);
    expect(graph, findsNothing);
    await poll(5, 50);
    expect(graph, findsOneWidget);
    await poll(8, 1, session: 2);
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    expect(graph, findsNothing);
    expect(tester.takeException(), isNull);
  });
}
