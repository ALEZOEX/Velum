import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  testWidgets('open all 188 servers and clear filters within their source', (
    tester,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected platform call'),
    );
    addTearDown(client.dispose);
    client.subscriptions.addAll(const [
      Subscription(id: 'a', title: 'Север', url: 'https://a.invalid'),
      Subscription(id: 'b', title: 'Север', url: 'https://b.invalid'),
    ]);
    for (var i = 0; i < 189; i++) {
      client.profiles.add(
        Profile(
          'socks5://192.0.2.1:${1000 + i}',
          'Node ${i.toString().padLeft(3, '0')}',
          id: 'node-$i',
          subscriptionId: i == 0 ? 'b' : 'a',
          favorite: i < 3,
        ),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MobileSubscriptions(
            client: client,
            onImport: () => fail('Unexpected import'),
            onSelected: () => fail('Unexpected selection'),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'Север');
    await tester.pumpAndSettle();
    final count = find.text('Серверы · 188');
    await tester.ensureVisible(count);
    await tester.pumpAndSettle();
    expect(
      tester
          .getSemantics(count)
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isTrue,
    );
    await tester.tap(count);
    await tester.pumpAndSettle();
    final all = find.textContaining('Профилей 188 из 189');
    expect(all, findsOneWidget);
    expect(find.text('Node 000'), findsNothing);
    await tester.tap(find.byTooltip('Только избранные'));
    await tester.enterText(find.byType(TextField), 'Node');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Протокол и транспорт'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(ChoiceChip, client.profiles.last.protocol),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Показать · 2'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Профилей 2 из 189'), findsOneWidget);
    await tester.tap(find.text('Все серверы этой подписки'));
    await tester.pumpAndSettle();
    expect(all, findsOneWidget);
    expect(find.text('Node 000'), findsNothing);
    expect(client.selected, 0);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(count.hitTestable(), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'Север',
    );
  });
}
