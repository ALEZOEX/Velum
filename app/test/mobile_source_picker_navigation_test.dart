import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

class _DelayedChoice extends VelumClient {
  _DelayedChoice()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );

  final finish = Completer<void>();
  int? requested;

  @override
  Future<void> activateProfile(int index) async {
    requested = index;
    await finish.future;
    selected = index;
    notifyListeners();
  }
}

Future<_DelayedChoice> _startChoice(WidgetTester tester) async {
  tester.view.physicalSize = const Size(450, 1050);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final client = _DelayedChoice()
    ..state = 'disconnected'
    ..subscriptions.add(
      const Subscription(id: 'a', title: 'Nodes', url: 'https://a.invalid'),
    );
  addTearDown(client.dispose);
  for (final name in ['Alpha', 'Beta']) {
    client.profiles.add(
      Profile(
        'trojan://fake@$name.invalid:443',
        name,
        id: name,
        subscriptionId: 'a',
      ),
    );
  }
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: MobileSubscriptions(
          client: client,
          onImport: () => fail('Unexpected import'),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Серверы · 2'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Beta'));
  await tester.pump();
  expect(client.requested, 1);
  return client;
}

void main() {
  testWidgets('a delayed source selection cannot pop the protocol filter', (
    tester,
  ) async {
    final client = await _startChoice(tester);
    final filter = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == 'Протокол и транспорт',
    );
    await tester.tap(filter);
    await tester.pumpAndSettle();
    final sheet = find.text('Показать · 2');
    expect(sheet.hitTestable(), findsOneWidget);
    client.finish.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(client.selected, 1);
    expect(sheet.hitTestable(), findsOneWidget);
    await tester.tap(sheet);
    await tester.pumpAndSettle();
    expect(find.byType(MobileServers), findsOneWidget);
    await tester.tap(find.text('Beta'));
    await tester.pumpAndSettle();
    expect(find.byType(MobileServers), findsNothing);
  });

  testWidgets('back from the server picker discards late navigation', (
    tester,
  ) async {
    final client = await _startChoice(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    client.finish.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Серверы · 2'), findsOneWidget);
  });

  testWidgets('a replacement endpoint with the same ID keeps the picker open', (
    tester,
  ) async {
    final client = await _startChoice(tester);
    client.profiles[1] = Profile(
      'trojan://fake@replacement.invalid:443',
      'Replacement',
      id: 'Beta',
      subscriptionId: 'a',
    );
    client.finish.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Replacement'), findsOneWidget);
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    expect(client.requested, 0);
    expect(find.byType(MobileServers), findsNothing);
  });
}
