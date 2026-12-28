import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_server_copy.dart';

void main() {
  testWidgets('inactive invalidates the personal copy before the next frame', (
    t,
  ) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final calls = <String>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, _) {
        calls.add(method.toString());
        fail('Unexpected platform call');
      },
    );
    addTearDown(client.dispose);
    final source = parseProfile(
      'vless://synthetic-user@edge.invalid:443?security=tls&sni=front.invalid#North',
      subscriptionId: 'fixture',
    );
    client.profiles.add(source);
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    final dialog = showMobileServerCopy(
      t.element(find.byType(Scaffold)),
      client,
      source,
    );
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextFormField).last, 'draft.invalid');
    final save = t
        .widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Сохранить копию'),
        )
        .onPressed!;

    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    save();
    await t.pumpAndSettle();

    expect(calls, isEmpty);
    expect(client.profiles, [source]);
    expect(find.byType(TextFormField, skipOffstage: false), findsNothing);
    expect(find.text('draft.invalid', skipOffstage: false), findsNothing);
    expect(find.text('Личная копия скрыта.'), findsOneWidget);
    await t.tap(find.text('Показать'));
    await t.pumpAndSettle();
    expect(
      t.widget<TextFormField>(find.byType(TextFormField).last).initialValue,
      'draft.invalid',
    );
    save();
    await t.pumpAndSettle();
    expect(find.text('Сохранить копию'), findsOneWidget);
    expect(calls, isEmpty);
    await t.tap(find.text('Отмена'));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    await dialog;
  });
}
