import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

void main() {
  testWidgets('Servers tab keeps the SNI search and protocol on return', (
    t,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected platform call'),
    )..state = 'disconnected';
    addTearDown(client.dispose);
    client.profiles.addAll([
      for (var i = 0; i < 188; i++)
        parseProfile(
          '${i.isEven ? 'trojan' : 'vless'}://test@192.0.2.1:443?security=tls&sni=front.${'same-region.' * 4}node$i.invalid#${'Северная Европа ' * 4}',
        ),
    ]);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await t.tap(target.hitTestable());
      await t.pumpAndSettle();
    }

    final tabs = find.byType(NavigationDestination);
    await tap(tabs.at(1));
    await t.enterText(find.byType(TextField), 'node18');
    await t.pumpAndSettle();
    await tap(find.byTooltip('Протокол и транспорт'));
    await tap(find.widgetWithText(ChoiceChip, 'VLESS'));
    await tap(find.text('Показать · 4'));
    expect(find.textContaining('Профилей 4 из 188'), findsOneWidget);
    await tap(tabs.first);
    await tap(tabs.at(1));
    expect(find.text('node18'), findsOneWidget);
    expect(find.textContaining('Профилей 4 из 188'), findsOneWidget);
    await tap(find.byTooltip('Сбросить протокол и транспорт'));
    expect(find.textContaining('Профилей 9 из 188'), findsOneWidget);
    await tap(find.byTooltip('Очистить поиск'));
    expect(find.textContaining('Профилей 188'), findsOneWidget);
  });
}
