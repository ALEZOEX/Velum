import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );

  final removed = <String>[];

  @override
  Future<void> removeSubscription(String id) async {
    removed.add(id);
  }
}

void main() {
  Future<_Client> openRemoval(
    WidgetTester tester,
    String first,
    String second,
  ) async {
    final client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    client.subscriptions.addAll([
      Subscription(id: 'a', title: first, url: 'https://example.invalid/a'),
      Subscription(id: 'b', title: second, url: 'https://example.invalid/b'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MobileSubscriptions(
            client: client,
            sourceId: 'b',
            onImport: () => fail('Unexpected import'),
          ),
        ),
      ),
    );
    final remove = find.text('Удалить подписку');
    await tester.ensureVisible(remove);
    await tester.pumpAndSettle();
    await tester.tap(remove);
    await tester.pumpAndSettle();
    return client;
  }

  testWidgets('scoped confirmation keeps the global number and masks titles', (
    tester,
  ) async {
    final client = await openRemoval(
      tester,
      'Bearer private-a',
      'Bearer private-b',
    );
    expect(find.text('№2 Подписка'), findsOneWidget);
    expect(find.textContaining('«№2 Подписка»'), findsOneWidget);
    expect(find.textContaining('private-'), findsNothing);
    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();
    expect(client.removed, ['b']);
  });

  for (final change in ['label', 'revision']) {
    testWidgets('a changed $change requires fresh confirmation', (
      tester,
    ) async {
      final client = await openRemoval(tester, 'Север', 'Север');
      expect(find.textContaining('«№2 Север»'), findsOneWidget);
      if (change == 'label') {
        client.subscriptions.removeAt(0);
      } else {
        client.subscriptions[1] = client.subscriptions[1].copyWith(
          lastUpdated: DateTime.utc(2026, 12, 1),
        );
      }
      await tester.tap(find.text('Удалить'));
      await tester.pumpAndSettle();
      expect(client.removed, isEmpty);
      expect(
        find.textContaining('Проверьте выбор перед удалением'),
        findsOneWidget,
      );
    });
  }
}
