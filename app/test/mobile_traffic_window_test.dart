import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_traffic.dart';

void main() {
  testWidgets('diagnostics weights observations once per uptime second', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    Future<void> poll(int time, int? down, {bool uid = false}) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MobileTraffic(
                diagnostics: true,
                appOnly: uid,
                bytes: 10000,
                uptime: time,
                downloadRate: down,
                uploadRate: 5,
              ),
            ),
          ),
        ),
      );
    }

    await poll(0, 900);
    await poll(1, 200);
    await poll(1, 100);
    await poll(5, 0);
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();
    expect(find.text('Средняя ≈ 20 Б/с'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('Отдача · пик 5 Б/с.*Средняя ≈ 5 Б/с')),
      findsOneWidget,
    );
    expect(find.byType(ChoiceChip), findsNothing);

    Future<void> select(int minutes) async {
      final chip = find.text('$minutes мин');
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
    }

    for (var t = 9; t <= 61; t += 4) {
      await poll(t, 0);
    }
    expect(find.text('Приём · пик 100 Б/с'), findsOneWidget);
    expect(find.text('Средняя ≈ 0 Б/с'), findsOneWidget);
    expect(find.text('15 мин'), findsNothing);
    await select(5);
    expect(find.text('Замеры за последние 61 с'), findsOneWidget);
    expect(find.text('Приём · пик 900 Б/с'), findsOneWidget);
    expect(find.text('Средняя ≈ 2 Б/с'), findsOneWidget);

    for (var t = 65; t <= 301; t += 4) {
      await poll(t, 0);
    }
    expect(find.text('Замеры за последние 300 с'), findsOneWidget);
    await select(15);
    expect(find.text('Замеры за последние 301 с'), findsOneWidget);
    for (var t = 305; t <= 905; t += 4) {
      await poll(t, 0);
    }
    expect(find.text('Замеры за последние 900 с'), findsOneWidget);
    expect(find.text('Приём · пик 0 Б/с'), findsOneWidget);
    await select(1);
    expect(find.text('Замеры за последние 60 с'), findsOneWidget);
    await poll(906, 10, uid: true);
    expect(find.byType(ChoiceChip), findsNothing);
    expect(find.textContaining('Velum (UID)'), findsOneWidget);
    expect(find.textContaining('Средняя ≈'), findsNothing);
    await poll(909, 20, uid: true);
    expect(find.text('Средняя ≈ 20 Б/с'), findsOneWidget);
    await poll(912, null, uid: true);
    expect(find.textContaining('Средняя ≈'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
