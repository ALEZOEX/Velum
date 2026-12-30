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
      final forgotten = <String>[];
      final client = VelumClient.android(
        directory: directory,
        request: (method, body) async {
          expect(method, 'forgetSource');
          forgotten.add(body!['source'] as String);
          return {'forgotten': true};
        },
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
      await tester.tap(find.text('Управление').first);
      await tester.pumpAndSettle();
      expect(find.text('А'), findsOneWidget);
      expect(find.text('Б'), findsNothing);
      final remove = find.text('Удалить подписку');
      await tester.ensureVisible(remove);
      await tester.pumpAndSettle();
      expect(find.textContaining('отключите VPN'), findsWidgets);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(find.text('Подтвердите удаление'), findsNothing);
      client.state = 'disconnected';
      client.settings['autoConnect'] = true;
      client.notifyListeners();
      await tester.pumpAndSettle();
      expect(tester.getSemantics(remove).label, 'Удалить подписку');
      expect(
        tester
            .widget<Tooltip>(
              find.ancestor(of: remove, matching: find.byType(Tooltip)).first,
            )
            .excludeFromSemantics,
        isTrue,
      );
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(find.textContaining('«А» и все её серверы'), findsOneWidget);
      expect(
        find.textContaining('Автоподключение при запуске'),
        findsOneWidget,
      );
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(client.subscriptions, hasLength(2));
      expect(client.profiles, hasLength(4));
      expect(client.settings['autoConnect'], isTrue);
      expect(forgotten, isEmpty);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Удалить'));
      // Alternate real file operations with frames for the fake async zone.
      var saved = false;
      client.addListener(() {
        saved =
            !client.profileSelectionLocked && client.subscriptions.length == 1;
      });
      for (var i = 0; i < 100 && !saved; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(saved, isTrue);
      expect(forgotten, ['ca978112ca1bbdca']); // Source marker for "a".
      expect(client.subscriptions.single.id, 'b');
      expect(client.profiles.map((p) => p.id), ['3', '4']);
      expect(client.settings['autoConnect'], isFalse);
      await tester.tap(find.text('Назад к подпискам'));
      await tester.pumpAndSettle();
      expect(find.text('Б'), findsOneWidget);
      expect(find.text('А'), findsNothing);
    },
  );

  for (final hide in [true, false]) {
    testWidgets('one server removal, persistent = $hide', (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final directory = Directory.systemTemp.createTempSync(
        'subscription-hidden-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final client = VelumClient.android(
        directory: directory,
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
      const server = Profile(
        'socks5://192.0.2.1:101',
        'One',
        id: '1',
        subscriptionId: 'a',
      );
      client.profiles.add(server);
      client.settings['autoConnect'] = true;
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

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      Future<void> save(Finder target) async {
        var saved = false;
        void onSave() => saved = true;
        client.addListener(onSave);
        await tap(target);
        for (var i = 0; i < 100 && !saved; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        client.removeListener(onSave);
        await tester.pumpAndSettle();
        expect(saved, isTrue);
      }

      await tap(find.text('Серверы · 1'));
      await tap(find.byTooltip('Действия с сервером'));
      await tap(find.text('Удалить'));
      expect(
        find.textContaining('Автоподключение при запуске'),
        findsOneWidget,
      );
      await save(
        find.text(hide ? 'Скрыть при обновлениях' : 'Удалить один раз'),
      );
      expect(client.profiles, isEmpty);
      expect(client.settings['autoConnect'], isFalse);
      expect(client.subscriptions.single.hiddenServers, {
        if (hide) server.providerDigest,
      });
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Серверы · 0'), findsOneWidget);
      final restore = find.text('Вернуть все при следующем обновлении');
      if (hide) {
        expect(find.text('Скрыто серверов · 1'), findsOneWidget);
        await save(restore);
        expect(client.subscriptions.single.hiddenServers, isEmpty);
        expect(client.profiles, isEmpty);
        expect(
          find.textContaining('При следующем обновлении вернутся'),
          findsOneWidget,
        );
      }
      expect(restore, findsNothing);
    });
  }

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
