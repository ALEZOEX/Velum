import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      ) {
    state = 'disconnected';
    subscriptions.add(
      const Subscription(
        id: 'group',
        title: 'North',
        url: 'https://example.invalid/private-list',
      ),
    );
    profiles.addAll(
      List.generate(
        188,
        (i) => Profile(
          'vless://private-id@192.0.2.1:443?security=tls&type=xhttp'
              '&sni=node$i.invalid&host=private.invalid#North',
          'North',
          id: 'choice-$i',
          subscriptionId: 'group',
        ),
      ),
    );
  }

  final choices = <String>[];

  @override
  Future<void> activateProfile(int index) async {
    choices.add(profiles[index].id);
    selected = index;
    notifyListeners();
  }
}

void main() {
  testWidgets('The last SNI match is visible and tappable above the keyboard', (
    t,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    final open = find.byKey(const ValueKey('quick-server'));
    await t.ensureVisible(open);
    await t.tap(open);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'NODE187.invalid');
    t.view.viewInsets = const FakeViewPadding(bottom: 320);
    await t.pumpAndSettle();

    expect(find.text('Профилей 1 из 188'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(find.textContaining('vless://'), findsNothing);
    final sni = find.text('SNI · node187.invalid');
    expect(sni.hitTestable(), findsOneWidget);
    await t.tap(sni);
    await t.pumpAndSettle();
    expect(client.choices, ['choice-187']);
    expect(find.byKey(const ValueKey('quick-picker-content')), findsNothing);
    expect(t.takeException(), isNull);
  });
}
