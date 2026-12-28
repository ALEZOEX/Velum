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

  final edits = <(String, String)>[];

  @override
  Future<void> edit(int index, String uri, String name) async {
    edits.add((profiles[index].id, uri));
  }

  void reorderFeed() {
    profiles.setAll(0, [_beta, _alpha]);
    selected = 1;
    notifyListeners();
  }
}

void main() {
  for (final reorder in [false, true]) {
    testWidgets('Home keeps edit target across feed reorder=$reorder', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final client = _EditClient()
        ..state = 'disconnected'
        ..subscriptions.add(
          const Subscription(
            id: 'feed',
            title: 'Nodes',
            url: 'https://example.invalid/feed',
          ),
        )
        ..profiles.addAll([_alpha, _beta]);
      addTearDown(client.dispose);
      await tester.pumpWidget(VelumApp(client: client, initialize: false));
      await tester.pumpAndSettle();

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap(find.byKey(const ValueKey('nav-1')));
      await tester.enterText(find.byType(TextField), 'Alpha');
      await tester.pumpAndSettle();
      await tap(find.byTooltip('Параметры сервера и QR'));
      await tap(find.text('Изменить профиль'));
      final field = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(field).controller!.text, _alpha.uri);
      await tester.enterText(field, _replacement);
      if (reorder) {
        client.reorderFeed();
        await tester.pump();
      }
      await tap(find.widgetWithText(FilledButton, 'Сохранить'));

      // A stale dialog may be rejected, but it must never edit Beta.
      if (reorder && client.edits.isEmpty) {
        expect(find.textContaining('изменился'), findsOneWidget);
      } else {
        expect(client.edits, [(_alpha.id, _replacement)]);
      }
    });
  }
}
