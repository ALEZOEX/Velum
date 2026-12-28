import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

void main() {
  for (final (size, scale) in [
    (const Size(320, 568), 2.0),
    (const Size(390, 844), 1.0),
  ]) {
    testWidgets(
      'Empty import actions expose tappable labels at $size x$scale',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final semantics = tester.ensureSemantics();
        addTearDown(semantics.dispose);
        final client = VelumClient.android(
          directory: Directory('unused'),
          request: (method, _) async => fail(method),
        )..state = 'disconnected';
        addTearDown(client.dispose);
        await tester.pumpWidget(MobileApp(client: client));
        await tester.pumpAndSettle();

        for (var tab = 0; tab < 3; tab++) {
          if (tab > 0) {
            await tester.tap(find.byType(NavigationDestination).at(tab));
            await tester.pumpAndSettle();
          }
          for (final (key, label) in [
            ('empty-add', 'Добавить'),
            ('empty-paste', 'Вставить ссылку'),
            ('empty-qr', 'Сканировать QR-код'),
          ]) {
            final button = find.byKey(ValueKey(key));
            await tester.ensureVisible(button);
            await tester.pumpAndSettle();
            expect(button.hitTestable(), findsOneWidget);
            final node = tester.getSemantics(button);
            expect(node.label, label);
            expect(
              node.getSemanticsData().hasAction(SemanticsAction.tap),
              isTrue,
            );
            expect(node.rect.shortestSide, greaterThanOrEqualTo(48));
          }
        }
      },
    );
  }
}
