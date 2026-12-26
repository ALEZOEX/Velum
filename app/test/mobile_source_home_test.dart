import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) => fail('Unexpected platform call: $method'),
      );

  @override
  Future<void> select(int index) async {
    selected = index;
    notifyListeners();
  }
}

void main() {
  testWidgets('Subscription count opens its own feed and selects XHTTP on VPN', (
    tester,
  ) async {
    final client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Profile endpoint(String source) => Profile(
      'vless://synthetic@192.0.2.1:443?security=tls&type=xhttp&sni=front.invalid',
      'Осло',
      id: '$source-xhttp',
      subscriptionId: source,
    );

    for (final id in ['north', 'south']) {
      client.subscriptions.add(
        Subscription(id: id, title: 'Север', url: 'https://feed.invalid/$id'),
      );
    }
    client.profiles.addAll([
      endpoint('south'),
      for (var i = 0; i < 187; i++)
        Profile(
          'trojan://fake@192.0.2.2:443?sni=node$i.invalid',
          'Берлин $i',
          id: 'node-$i',
          subscriptionId: 'north',
        ),
      endpoint('north'),
    ]);
    client.selected = 1;

    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(MobileApp(client: client));
    await tester.pumpAndSettle();
    await tap(find.byType(NavigationDestination).at(2));
    await tap(find.text('Серверы · 188'));
    expect(find.textContaining('Профилей 188 из 189'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'front.invalid');
    await tester.pumpAndSettle();
    expect(find.textContaining('Профилей 1 из 189'), findsOneWidget);
    await tap(find.text('Осло'));

    expect(client.profiles[client.selected].id, 'north-xhttp');
    final bar = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(bar.selectedIndex, 0);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('quick-server')),
        matching: find.text('Осло'),
      ),
      findsOneWidget,
    );
  });
}
