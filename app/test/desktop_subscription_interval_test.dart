import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

class _Client extends VelumClient {
  _Client(int minutes, bool automatic) : super(directory: Directory('unused')) {
    profiles.add(
      const Profile(
        'socks5://example.invalid:443',
        'Server',
        id: '1',
        subscriptionId: 'a',
      ),
    );
    subscriptions.add(
      Subscription(
        id: 'a',
        title: 'Source A',
        url: 'https://provider.invalid/feed',
        intervalMinutes: minutes,
        autoUpdate: automatic,
      ),
    );
    state = 'disconnected';
  }

  final edits = <(String, int?, bool?)>[];

  @override
  Future<void> configureSubscription(
    String id, {
    String? title,
    String? userAgent,
    bool? autoUpdate,
    int? intervalMinutes,
  }) async {
    edits.add((id, intervalMinutes, autoUpdate));
  }
}

void main() {
  testWidgets('Server list shows the exact schedule', (tester) async {
    final client = _Client(10079, true);
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-1')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Добавить провайдера или сервер'), findsOneWidget);
    expect(find.text('10079 мин'), findsOneWidget);
  });

  testWidgets('Replacement subscription cannot receive a stale preset', (
    tester,
  ) async {
    final client = _Client(90, false);
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView).first, const Offset(0, -320));
    await tester.pumpAndSettle();
    expect(find.text("Вручную"), findsOneWidget);
    await tester.tap(find.byTooltip('Настройки подписки'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButton<int>));
    await tester.pumpAndSettle();
    client.subscriptions[0] = client.subscriptions.first.copyWith(title: 'New');
    await tester.tap(find.text('2 ч').last);
    await tester.pumpAndSettle();
    expect(client.edits, isEmpty);
  });

  for (final (minutes, automatic, label) in [
    (15, true, '15 мин'),
    (90, false, 'Вручную'),
    (90, true, '90 мин'),
    (10079, true, '10079 мин'),
  ]) {
    testWidgets('Desktop schedule $minutes minutes, automatic $automatic', (
      tester,
    ) async {
      final client = _Client(minutes, automatic);
      addTearDown(client.dispose);
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(VelumApp(client: client, initialize: false));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView).first, const Offset(0, -320));
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      await tester.tap(find.byTooltip('Настройки подписки'));
      await tester.pumpAndSettle();
      final dropdown = find.byType(DropdownButton<int>);
      expect(tester.widget<DropdownButton<int>>(dropdown).value, minutes);
      expect(
        find.descendant(of: dropdown, matching: find.text('$minutes мин')),
        findsOneWidget,
      );
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      expect(client.edits, isEmpty);
      await tester.tap(find.text('2 ч').last);
      await tester.pumpAndSettle();
      expect(client.edits, [('a', 120, null)]);
    });
  }
}
