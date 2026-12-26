import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client(String transport)
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      ) {
    state = 'disconnected';
    for (var i = 1; i <= 188; i++) {
      final sni = 'front.${'same-region.' * 4}node$i.invalid';
      profiles.add(
        Profile(
          'vless://test@192.0.2.1:443?security=tls&type=$transport&sni=$sni',
          i < 187 ? 'Узел $i' : 'Север',
          id: 'server-$i',
        ),
      );
    }
  }

  @override
  Future<void> activateProfile(int index) async {
    selected = index;
    notifyListeners();
  }
}

void main() {
  for (final transport in ['xhttp', 'tcp']) {
    testWidgets(
      'Quick picker shows distinct $transport SNI suffixes and picks server 188',
      (t) async {
        final client = _Client(transport);
        addTearDown(client.dispose);
        t.view.physicalSize = const Size(320, 568);
        t.view.devicePixelRatio = 1;
        t.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        final choices = <int>[];
        await t.pumpWidget(
          MaterialApp(
            theme: arenaTheme(Brightness.dark),
            home: Scaffold(
              body: MobileServers(
                quickPick: true,
                client: client,
                onSelected: () => choices.add(client.selected),
                onImport: () => fail('Unexpected import'),
              ),
            ),
          ),
        );
        await t.enterText(find.byType(TextField), 'Север $transport');
        await t.pumpAndSettle();
        for (final profile in client.profiles.skip(186)) {
          final label = 'SNI · ${profile.sni}';
          final text = find.text(label);
          await t.ensureVisible(text);
          await t.pumpAndSettle();
          final paragraph = t.renderObject<RenderParagraph>(text);
          final end = label.indexOf('.invalid');
          expect(
            paragraph.getBoxesForSelection(
              TextSelection(baseOffset: end - 1, extentOffset: end),
            ),
            isNotEmpty,
            reason:
                'The distinguishing digit must be laid out before selection',
          );
        }
        await t.enterText(find.byType(TextField), 'node188.invalid');
        await t.pumpAndSettle();
        expect(find.text('№188'), findsOneWidget);
        expect(find.text('№187'), findsNothing);
        final info = find.byTooltip('Параметры сервера');
        await t.ensureVisible(info);
        await t.tap(info);
        await t.pumpAndSettle();
        final sni = find.text(client.profiles.last.sni);
        await t.ensureVisible(sni);
        await t.pumpAndSettle();
        expect(sni.hitTestable(), findsOneWidget);
        expect(find.textContaining('vless://'), findsNothing);
        expect(choices, isEmpty);
        final choose = find.text('Выбрать сервер');
        await t.ensureVisible(choose);
        await t.pumpAndSettle();
        await t.tap(choose);
        await t.pumpAndSettle();
        expect(choices, [187]);
      },
    );
  }
}
