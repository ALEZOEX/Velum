import 'dart:ui' show Tristate;

import 'package:velum/arena_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

class _Client extends VelumClient {
  final activations = <int>[];

  @override
  Future<void> activateProfile(int index) async {
    activations.add(index);
    selected = index;
    notifyListeners();
  }

  void lock() {
    busy = true;
    notifyListeners();
  }
}

void main() {
  testWidgets('keyboard and screen reader agree on group and profile state', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    client.subscriptions.add(
      const Subscription(id: 's', url: 'https://example.test', title: 'Nodes'),
    );
    client.profiles.addAll(
      parseSubscriptionBody(
        'vless://synthetic@192.0.2.1:443#First\nvless://synthetic@192.0.2.2:443#Second',
        subscriptionId: 's',
      ),
    );
    client.selected = 0;
    final inspected = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaServers(
            client: client,
            onImport: () {},
            onInspect: inspected.add,
            onSubscriptions: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> key(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    Future<void> tabTo(Finder target) async {
      final element = tester.element(target);
      for (var i = 0; i < 30; i++) {
        if (Focus.of(element).hasPrimaryFocus) return;
        await key(LogicalKeyboardKey.tab);
      }
      fail('Cannot reach $target');
    }

    final group = find.text('Nodes');
    final first = find.text('First');
    final second = find.text('Second');
    await tabTo(group);
    await key(LogicalKeyboardKey.space);
    expect(second, findsNothing);
    expect(
      tester.getSemantics(group),
      isSemantics(isExpanded: false, hasExpandedState: true),
    );
    await key(LogicalKeyboardKey.enter);
    expect(tester.getSemantics(group), isSemantics(isExpanded: true));
    expect(
      tester.getSemantics(first),
      isSemantics(isSelected: true, isEnabled: false),
    );
    await tabTo(second);
    await key(LogicalKeyboardKey.enter);
    expect(client.activations, [1]);
    expect(
      tester.getSemantics(second).flagsCollection.isSelected,
      Tristate.isTrue,
    );
    final inspect = find.byTooltip('Параметры сервера и QR').last;
    await tabTo(
      find.descendant(of: inspect, matching: find.byType(ArenaGlyph)),
    );
    await key(LogicalKeyboardKey.enter);
    expect(inspected, [1]);
    client.lock();
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(find.byTooltip('В избранное').first),
      isSemantics(isButton: true, isEnabled: false, hasTapAction: false),
    );
    expect(
      tester.getSemantics(first).flagsCollection.isEnabled,
      Tristate.isFalse,
    );
  });
}
