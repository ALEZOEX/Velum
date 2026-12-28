import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, body) async => throw StateError('Unexpected $method'),
      ) {
    state = 'disconnected';
    profiles.addAll([
      parseProfile(
        'vless://synthetic@192.0.2.1:443?security=tls&type=xhttp&sni=front-edge.northern.example.org#North',
      ),
      parseProfile(
        'trojan://synthetic@192.0.2.1:443?sni=south.example.org#South',
      ),
    ]);
  }

  @override
  Future<void> activateProfile(int index) async {
    selected = index;
    notifyListeners();
  }
}

void main() {
  setUpAll(() async {
    await (FontLoader('ArenaMono')
          ..addFont(rootBundle.load('assets/fonts/NotoSansMono-Regular.ttf')))
        .load();
    await (FontLoader(
      'ArenaSans',
    )..addFont(rootBundle.load('assets/fonts/NotoSans-Regular.ttf'))).load();
  });

  for (final size in [const Size(320, 568), const Size(1024, 768)]) {
    testWidgets('Home SNI opens quick selection at $size and 150%', (t) async {
      final client = _Client();
      addTearDown(client.dispose);
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();

      final card = find.byKey(const ValueKey('quick-server'));
      final sni = find.text('SNI · front-edge.northern.example.org');
      await t.ensureVisible(card);
      await t.pumpAndSettle();
      expect(t.getSize(card).shortestSide, greaterThanOrEqualTo(48));
      expect(find.text('VLESS · XHTTP · TLS').hitTestable(), findsOneWidget);
      expect(t.renderObject<RenderParagraph>(sni).didExceedMaxLines, isFalse);
      expect(find.textContaining('synthetic'), findsNothing);
      await t.tap(sni);
      await t.pumpAndSettle();
      expect(find.text('Выбор сервера'), findsOneWidget);
      final south = find.descendant(
        of: find.byKey(const ValueKey('quick-picker-content')),
        matching: find.widgetWithText(ListTile, 'South'),
      );
      await t.ensureVisible(south);
      await t.pumpAndSettle();
      await t.tap(south);
      await t.pumpAndSettle();
      expect(client.selected, 1);
      expect(find.text('Выбор сервера'), findsNothing);
      expect(
        find.descendant(
          of: card,
          matching: find.text('SNI · south.example.org'),
        ),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    });
  }
}
