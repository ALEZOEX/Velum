import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';

const _source = 'https://sub.invalid/first';
const _defaults = Subscription(id: '', url: '', title: '');

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      ) {
    state = 'disconnected';
    subscriptions.add(
      Subscription(
        id: 'sub-${stableId(_source)}',
        url: _source,
        title: 'Saved',
        originalOnly: true,
        userAgent: 'PrivateAgent/1',
      ),
    );
  }

  final requests = <(String, bool?, bool)>[];

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    expect(text, _source);
    final agent = subscriptions.single.copyWith(userAgent: userAgent).userAgent;
    requests.add((agent, fullXray, resetSourceFormat));
  }
}

void main() {
  for (final (action, expected) in [
    (null, ('PrivateAgent/1', false, false)),
    ('Сбросить User-Agent', (_defaults.userAgent, false, false)),
    ('Включить поиск расширенного списка', (_defaults.userAgent, null, true)),
  ]) {
    testWidgets('Saved custom agent on reimport: ${action ?? "preserve"}', (
      tester,
    ) async {
      final client = _Client();
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showArenaImport(context, client),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        final target = find.text(label);
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap('Open');
      await tester.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        _source,
      );
      await tester.pumpAndSettle();
      if (action != null) {
        await tap(action);
        expect(find.textContaining('вернём стандартный'), findsOneWidget);
      }
      expect(find.textContaining('PrivateAgent'), findsNothing);
      expect(client.requests, isEmpty);
      await tap('Добавить провайдера');
      expect(client.requests, [expected]);
    });
  }
}
