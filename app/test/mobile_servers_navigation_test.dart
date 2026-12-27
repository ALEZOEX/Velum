import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  testWidgets(
    'The servers tab returns to the same rows and previews a hidden selection',
    (t) async {
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      )..state = 'disconnected';
      addTearDown(client.dispose);
      for (final id in ['a', 'b']) {
        client.subscriptions.add(
          Subscription(id: id, title: id, url: 'https://$id.invalid'),
        );
      }
      client.profiles.addAll([
        for (var i = 0; i < 193; i++)
          Profile(
            'trojan://synthetic@node$i.invalid:443?sni=front$i.invalid',
            i == 192 ? 'Юг' : 'Север $i',
            id: 'server-$i',
            subscriptionId: i.isEven ? 'a' : 'b',
          ),
      ]);
      client.selected = 192;
      t.view.physicalSize = const Size(320, 568);
      t.view.devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      Future<void> tap(Finder target) async {
        await t.tap(target.hitTestable());
        await t.pumpAndSettle();
      }

      ScrollController controller() => t
          .widget<CustomScrollView>(
            find.descendant(
              of: find.byType(MobileServers),
              matching: find.byType(CustomScrollView),
            ),
          )
          .controller!;
      final tabs = find.byType(NavigationDestination);
      final top = find.byTooltip('К началу списка');
      final current = find.byTooltip('Текущий сервер');
      await tap(tabs.at(1));
      await t.enterText(find.byType(TextField), 'Север');
      await t.pumpAndSettle();
      controller().jumpTo(4600);
      await t.pumpAndSettle();
      expect(top.hitTestable(), findsOneWidget);
      expect(current, findsNothing);
      final offset = controller().offset;
      final visible = find.byType(ListTile).hitTestable();
      final title = (t.widget<ListTile>(visible.first).title! as Text).data!;
      await tap(tabs.first);
      await tap(tabs.at(1));
      expect(controller().offset, offset);
      expect(find.text(title), findsOneWidget);
      expect(t.getSize(top).shortestSide, greaterThanOrEqualTo(48));
      await tap(top);
      expect(controller().offset, 0);
      expect(t.getSize(current).shortestSide, greaterThanOrEqualTo(48));
      await tap(current);
      expect(find.text('front192.invalid'), findsOneWidget);
      expect(find.text('Выбрать сервер'), findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text('Север'), findsOneWidget);
      expect(find.textContaining('Профилей 192 из 193'), findsOneWidget);
      await tap(find.byTooltip('Только избранные'));
      final reset = find.text('Сбросить фильтры');
      await t.ensureVisible(reset);
      await t.pumpAndSettle();
      await tap(reset);
      expect(client.selected, 192);
      expect(find.textContaining('Профилей 193'), findsOneWidget);
      client.state = 'running';
      client.status = {'activeProfile': 'other'};
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(current, findsNothing);
      await t.enterText(find.byType(TextField), 'Юг');
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.byType(ListTile),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pumpAndSettle();
      expect(t.widget<ListTile>(find.byType(ListTile)).selected, isFalse);
      expect(client.selected, 192);
      expect(t.takeException(), isNull);
    },
  );
}
