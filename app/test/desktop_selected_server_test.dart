import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

void main() {
  testWidgets('Reveal selection across folded groups, filters and lazy rows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(510, 610);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = VelumClient();
    addTearDown(client.dispose);
    client.subscriptions.add(
      const Subscription(
        id: 'feed',
        title: 'Nodes',
        url: 'https://example.test',
      ),
    );
    client.profiles.addAll([
      for (var i = 0; i < 193; i++)
        parseProfile(
          'vless://test@node$i.invalid:443#North-$i',
          subscriptionId: 'feed',
        ),
    ]);
    client.selected = 191;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData.fromView(tester.view)
                .copyWith(textScaler: TextScaler.linear(1.5)),
            child: ArenaServers(
              client: client,
              onImport: () {},
              onInspect: (_) {},
              onSubscriptions: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tap(Finder f) async {
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tap(find.text('Nodes'));
    await tap(find.byTooltip('К выбранному серверу (Ctrl+J)'));
    final target = find.text('North-191').hitTestable();
    expect(target, findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'absent');
    await tester.pumpAndSettle();
    expect(target, findsNothing);
    const reveal = 'К выбранному серверу (Ctrl+J) — сбросить фильтры';
    expect(find.bySemanticsLabel(reveal), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(target, findsOneWidget);
    expect(client.selected, 191);
    expect(client.running, isFalse);
  });
}
