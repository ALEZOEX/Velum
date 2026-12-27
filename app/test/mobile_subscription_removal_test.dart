import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  testWidgets(
    'cancel, protect active VPN, then remove only the chosen source',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'subscription-removal-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) => fail('Unexpected platform call'),
      )..state = 'running';
      addTearDown(client.dispose);
      client.subscriptions.addAll(const [
        Subscription(id: 'a', title: 'А', url: 'https://example.invalid/a'),
        Subscription(id: 'b', title: 'Б', url: 'https://example.invalid/b'),
      ]);
      client.profiles.addAll(const [
        Profile('socks5://192.0.2.1:101', 'One', id: '1', subscriptionId: 'a'),
        Profile('socks5://192.0.2.1:102', 'Two', id: '2', subscriptionId: 'a'),
        Profile(
          'socks5://192.0.2.1:103',
          'Three',
          id: '3',
          subscriptionId: 'b',
        ),
        Profile('socks5://192.0.2.1:104', 'Four', id: '4'),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: client,
              builder: (_, _) => MobileSubscriptions(
                client: client,
                onImport: () => fail('Unexpected import'),
              ),
            ),
          ),
        ),
      );
      final remove = find.text('Удалить подписку').first;
      await tester.ensureVisible(remove);
      await tester.pumpAndSettle();
      expect(find.textContaining('отключите VPN'), findsWidgets);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(find.text('Подтвердите удаление'), findsNothing);
      client.state = 'disconnected';
      client.notifyListeners();
      await tester.pumpAndSettle();
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(find.textContaining('«А» и все её серверы'), findsOneWidget);
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(client.subscriptions, hasLength(2));
      expect(client.profiles, hasLength(4));
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Удалить'));
      // Alternate real file operations with frames for the fake async zone.
      var saved = false;
      client.addListener(() => saved = true);
      for (var i = 0; i < 100 && !saved; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(client.subscriptions.single.id, 'b');
      expect(client.profiles.map((p) => p.id), ['3', '4']);
    },
  );

  testWidgets('only subscription servers warn about reappearing', (
    tester,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    client.subscriptions.add(
      const Subscription(
        id: 'a',
        title: 'Источник',
        url: 'https://example.invalid/a',
      ),
    );
    client.profiles.addAll(const [
      Profile('socks5://192.0.2.1:101', 'One', id: '1', subscriptionId: 'a'),
      Profile('socks5://192.0.2.1:102', 'Two', id: '2'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MobileServers(
            client: client,
            onSelected: () {},
            onImport: () {},
          ),
        ),
      ),
    );
    for (final name in ['One', 'Two']) {
      final action = find.descendant(
        of: find.widgetWithText(ListTile, name),
        matching: find.byTooltip('Действия с сервером'),
      );
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Удалить'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Удалить сервер «$name»?'), findsOneWidget);
      expect(
        find.textContaining('вернётся'),
        name == 'One' ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
    }
  });
}
