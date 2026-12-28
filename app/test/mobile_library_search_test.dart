import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  testWidgets('Search and source picker share a narrow large-text layout', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    for (final id in ['North', 'South']) {
      client.subscriptions.add(
        Subscription(id: id, title: id, url: 'https://$id.invalid'),
      );
      for (var i = 0; i < 50; i++) {
        client.profiles.add(
          Profile(
            'vless://test@$id$i.invalid:443?security=tls',
            i == 49 ? 'Target $id' : 'Node $id $i',
            id: '$id-$i',
            subscriptionId: id,
          ),
        );
      }
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: MobileServers(
            client: client,
            onSelected: () {},
            onImport: () => fail('Unexpected import'),
          ),
        ),
      ),
    );
    final source = find.text('Все источники');
    final count = find.text('Подписок 2');
    expect(
      tester.getRect(source).right,
      lessThanOrEqualTo(tester.getRect(count).left),
    );
    expect(tester.getCenter(source).dy, closeTo(tester.getCenter(count).dy, 8));

    final search = find.byKey(const PageStorageKey('server-search'));
    await tester.enterText(search, 'target');
    await tester.pumpAndSettle();
    expect(find.text('Target North'), findsOneWidget);
    expect(find.text('Target South'), findsOneWidget);
    expect(find.text('Node North 0'), findsNothing);

    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('South').last);
    await tester.pumpAndSettle();
    expect(find.text('Target North'), findsNothing);
    expect(find.text('Target South'), findsOneWidget);

    await tester.tap(find.byTooltip('Очистить поиск'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);
    expect(find.text('Node South 0'), findsOneWidget);
    expect(find.text('Node North 0'), findsNothing);
  });
}
