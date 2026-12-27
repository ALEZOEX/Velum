import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  for (final scale in [1.0, 2.0]) {
    testWidgets('source controls precede usage and help at scale $scale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      )..state = 'disconnected';
      addTearDown(client.dispose);
      client.subscriptions.add(
        Subscription(
          id: 'a',
          title: 'Север',
          url: 'https://example.invalid/private-token',
          lastUpdated: DateTime.utc(2026),
          importSummary: 'Импортировано 1 из 1. Пропущено дублей 0.',
          importFormat: SubscriptionFormat.links,
        ),
      );
      client.profiles.add(
        const Profile('socks5://192.0.2.1:101', 'One', subscriptionId: 'a'),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: arenaTheme(Brightness.dark),
          home: Scaffold(
            body: MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      );

      final edit = find.widgetWithText(ListTile, 'Изменить');
      final link = find.widgetWithText(ListTile, 'Ссылка подписки');
      final remove = find.widgetWithText(TextButton, 'Удалить подписку');
      expect(
        tester.getSemantics(edit).label.split('\n'),
        containsAll(['Название и интервал обновления', 'Изменить']),
      );
      expect(
        tester.getSemantics(link).label.split('\n'),
        containsAll(['Ссылка подписки', 'Показать или изменить адрес']),
      );
      expect(find.textContaining('private-token'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('private-token')), findsNothing);
      final details = tester.getTopLeft(find.textContaining('Обновлено ')).dy;
      for (final action in [
        edit,
        link,
        find.widgetWithText(FilledButton, 'Обновить'),
        find.widgetWithText(OutlinedButton, 'Проверить ответ подписки'),
        remove,
      ]) {
        expect(tester.getSize(action).shortestSide, greaterThanOrEqualTo(48));
        expect(tester.getBottomLeft(action).dy, lessThanOrEqualTo(details));
      }
      expect(
        details,
        lessThan(
          tester.getTopLeft(find.text('Как считается число серверов')).dy,
        ),
      );
      await tester.ensureVisible(remove);
      await tester.pumpAndSettle();
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(
        find.text('Удалить подписку «Север» и все её серверы?'),
        findsOneWidget,
      );
      expect(client.profiles, hasLength(1));
      await tester.ensureVisible(find.text('Отмена'));
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(client.subscriptions, hasLength(1));
      expect(client.profiles, hasLength(1));
    });
  }
}
