import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_servers.dart';

void main() {
  testWidgets('Clearing a temporary search returns to the same servers', (
    t,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    client.profiles.addAll([
      for (var i = 0; i < 188; i++)
        Profile(
          'trojan://synthetic@node$i.invalid:443',
          'Север $i',
          id: 'server-$i',
        ),
    ]);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    await t.tap(find.byType(NavigationDestination).at(1));
    await t.pumpAndSettle();
    final list = find.descendant(
      of: find.byType(MobileServers),
      matching: find.byType(CustomScrollView),
    );
    ScrollController scroll() => t.widget<CustomScrollView>(list).controller!;
    scroll().jumpTo(4600);
    await t.pumpAndSettle();
    final visible = find.byType(ListTile).hitTestable();
    final title = (t.widget<ListTile>(visible.first).title! as Text).data!;
    final field = find.byType(TextField);
    await t.enterText(field, 'node1');
    await t.pumpAndSettle();
    expect(scroll().offset, 0);
    await t.enterText(field, 'node187.invalid');
    await t.pumpAndSettle();
    expect(find.text('Север 187'), findsOneWidget);
    final clear = find.byTooltip('Очистить поиск');
    expect(t.getSize(clear).shortestSide, greaterThanOrEqualTo(48));
    await t.tap(clear);
    await t.pumpAndSettle();
    expect(scroll().offset, 4600);
    expect(find.text(title).hitTestable(), findsOneWidget);

    await t.enterText(field, 'node187.invalid');
    await t.pumpAndSettle();
    final tabs = find.byType(NavigationDestination);
    await t.tap(tabs.first);
    await t.pumpAndSettle();
    await t.tap(tabs.at(1));
    await t.pumpAndSettle();
    expect(find.text('Север 187'), findsOneWidget);
    await t.tap(clear);
    await t.pumpAndSettle();
    expect(scroll().offset, 4600);
    expect(find.text(title).hitTestable(), findsOneWidget);
  });
}
