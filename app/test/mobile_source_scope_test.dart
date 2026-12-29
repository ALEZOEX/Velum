import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/apps');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const game = {'org.game': '7:first'};
  final calls = <String>[];
  final saves = <(String, Map<String, String>)>[];
  Completer<void>? barrier;
  bool? result;

  setUp(() {
    calls.clear();
    saves.clear();
    result = null;
    barrier = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return {
        'mode': 'only',
        'selected': ['org.global'],
        'apps': [
          {'label': 'Game', 'name': 'org.game', 'id': '7:first'},
          {'label': 'Chat', 'name': 'org.global', 'id': '8:other'},
        ],
      };
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    expect(calls, everyElement('list'));
  });

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label).last;
    await t.ensureVisible(target);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  Future<void> showRow(WidgetTester t, Finder target) async {
    final list = find.byType(CustomScrollView);
    final scroll = find
        .descendant(of: list, matching: find.byType(Scrollable))
        .first;
    await t.scrollUntilVisible(target, 160, scrollable: scroll, maxScrolls: 8);
    await t.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester t,
    String mode,
    Map<String, String> ids,
  ) async {
    t.view.physicalSize = const Size(350, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await Navigator.push<bool>(
                  context,
                  MaterialPageRoute<bool>(
                    builder: (_) => MobileAppScope.forSubscription(
                      initialMode: mode,
                      initialIdentities: ids,
                      onSave: (choice, identities) async {
                        saves.add((choice, identities));
                        await barrier?.future;
                      },
                    ),
                  ),
                );
              },
              child: const Text('Открыть'),
            ),
          ),
        ),
      ),
    );
    await tap(t, 'Открыть');
  }

  testWidgets('a changed subscription invalidates pending consent', (t) async {
    final ids = {...game};
    await open(t, 'except', ids);
    await tap(t, 'Сохранить');
    ids.clear();
    await tap(t, 'Согласен, применить');
    expect(saves, isEmpty);
    expect(find.textContaining('Не удалось сохранить выбор'), findsOneWidget);
    expect(result, isNull);
  });

  testWidgets('subscription bypass needs consent and waits for local save', (
    t,
  ) async {
    await open(t, 'except', game);
    expect(find.text('Напрямую'), findsOneWidget);
    await showRow(t, find.byKey(const ValueKey('org.global')));
    expect(
      t.widget<CheckboxListTile>(find.byKey(const ValueKey('org.game'))).value,
      isTrue,
    );
    expect(
      t
          .widget<CheckboxListTile>(find.byKey(const ValueKey('org.global')))
          .value,
      isFalse,
    );
    await tap(t, 'Сохранить');
    expect(find.textContaining('обычный IP'), findsWidgets);
    expect(find.textContaining('Lockdown'), findsWidgets);
    await tap(t, 'Отмена');
    expect(saves, isEmpty);
    await tap(t, 'Сохранить');
    barrier = Completer<void>();
    await tap(t, 'Согласен, применить');
    expect(saves.single.$1, 'except');
    expect(saves.single.$2, game);
    expect(() => saves.single.$2.clear(), throwsUnsupportedError);
    expect(find.text('Сохранение…'), findsOneWidget);
    barrier!.complete();
    await t.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets('stale identity stays unavailable until explicitly removed', (
    t,
  ) async {
    await open(t, 'only', {'org.game': '7:previous'});
    await t.tap(find.byTooltip('Обновить список'));
    await t.pumpAndSettle();
    await showRow(t, find.byTooltip('Снять отметку'));
    expect(find.textContaining('Приложение изменилось'), findsOneWidget);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await t.tap(find.byTooltip('Снять отметку'));
    await t.pumpAndSettle();
    await showRow(t, find.byKey(const ValueKey('org.game')));
    await tap(t, 'org.game');
    await tap(t, 'Сохранить');
    expect(find.textContaining('блокировки провайдера'), findsWidgets);
    await tap(t, 'Согласен, применить');
    expect(saves.single.$1, 'only');
    expect(saves.single.$2, game);
  });

  testWidgets(
    'return to provider requires consent and handles failure privately',
    (t) async {
      await open(t, 'only', game);
      await t.tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      await tap(t, 'Обход');
      await tap(t, 'Сохранить');
      expect(saves, isEmpty);
      expect(
        find.textContaining('общий выбор приложений Android'),
        findsWidgets,
      );
      barrier = Completer<void>();
      await tap(t, 'Согласен, применить');
      expect(saves.single.$1, 'all');
      expect(saves.single.$2, isEmpty);
      barrier!.completeError(StateError('secret'));
      await t.pumpAndSettle();
      expect(find.textContaining('secret'), findsNothing);
      expect(find.textContaining('Не удалось сохранить выбор'), findsOneWidget);
      expect(result, isNull);
    },
  );
}
