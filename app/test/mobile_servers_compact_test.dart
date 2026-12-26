import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

void main() {
  for (final (width, scale) in [(360.0, 1.0), (320.0, 2.0)]) {
    testWidgets('Active VPN server list at width $width and scale $scale', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 640);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      )..state = 'running';
      addTearDown(client.dispose);
      for (var i = 1; i <= 4; i++) {
        client.profiles.add(parseProfile('socks5://s$i.invalid:1080#Node$i'));
      }
      await tester.pumpWidget(MobileApp(client: client));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(NavigationDestination).at(1));
      await tester.pumpAndSettle();
      final viewport = tester.getRect(find.byType(CustomScrollView));
      if (scale == 1) {
        for (var i = 1; i <= 3; i++) {
          final tile = find.widgetWithText(ListTile, 'Node$i');
          expect(
            tester.getRect(tile).bottom,
            lessThanOrEqualTo(viewport.bottom),
          );
        }
      }
      expect(find.textContaining('Отключите VPN'), findsOneWidget);
      expect(find.text('Профилей 4  ·  TCP-адресов 4'), findsOneWidget);
      final help = find.byTooltip('Как измеряется пинг TCP');
      expect(tester.getSize(help).shortestSide, greaterThanOrEqualTo(48));
      await tester.tap(help);
      await tester.pumpAndSettle();
      expect(find.textContaining('не гарантирует работу VPN'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
