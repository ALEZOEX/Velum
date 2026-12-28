import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

const _alpha = Profile(
  'trojan://fake@192.0.2.1:443',
  'Alpha',
  id: 'alpha',
  subscriptionId: 'feed',
);
const _beta = Profile(
  'trojan://fake@192.0.2.2:443',
  'Beta',
  id: 'beta',
  subscriptionId: 'feed',
);
const _replacement = 'trojan://fake@192.0.2.3:443';

class _EditClient extends VelumClient {
  _EditClient() : super(directory: Directory('unused-edit-test'));

  final edits = <(String, String, String)>[];

  @override
  Future<void> edit(int index, String uri, String name) async {
    edits.add((profiles[index].id, uri, name));
  }

  void simulateChange(String scenario) {
    switch (scenario) {
      case 'reordered':
        profiles.setAll(0, [_beta, _alpha]);
        selected = 1;
      case 'removed':
        profiles.clear();
      case 'replaced':
        profiles[0] = _alpha.copyWith(uri: _beta.uri);
      case 'renamed':
        profiles[0] = _alpha.copyWith(name: 'New name');
      case 'other provider':
        profiles[0] = _alpha.copyWith(subscriptionId: 'other');
      case 'connected':
        state = 'running';
    }
    notifyListeners();
  }
}

void main() {
  for (final scenario in [
    'unchanged',
    'reordered',
    'removed',
    'replaced',
    'connected',
    'renamed',
    'other provider',
    'sensitive title',
  ]) {
    testWidgets('Home protects the open editor when $scenario', (tester) async {
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sensitive = scenario == 'sensitive title';
      final target = sensitive ? _alpha.copyWith(name: 'Alpha fake') : _alpha;
      final client = _EditClient()
        ..state = 'disconnected'
        ..subscriptions.add(
          const Subscription(
            id: 'feed',
            title: 'Nodes',
            url: 'https://example.invalid/feed',
          ),
        )
        ..profiles.addAll([target, _beta]);
      addTearDown(client.dispose);
      await tester.pumpWidget(VelumApp(client: client, initialize: false));
      await tester.pumpAndSettle();

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap(find.byKey(const ValueKey('nav-1')));
      await tester.enterText(find.byType(TextField), '192.0.2.1');
      await tester.pumpAndSettle();
      await tap(find.byTooltip('Параметры сервера и QR'));
      await tap(find.text('Изменить профиль'));
      final field = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(field).controller!.text, _alpha.uri);
      await tester.enterText(field, _replacement);
      client.simulateChange(scenario);
      await tester.pump();
      await tap(find.widgetWithText(FilledButton, 'Сохранить'));

      if (scenario == 'unchanged' || scenario == 'reordered' || sensitive) {
        expect(client.edits, [
          (_alpha.id, _replacement, sensitive ? 'TROJAN' : 'Alpha'),
        ]);
      } else {
        expect(client.edits, isEmpty);
        final reason = scenario == 'connected'
            ? 'Отключите текущий'
            : 'изменился';
        expect(find.textContaining(reason), findsOneWidget);
      }
    });
  }
}
