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
  const first = {'label': 'First', 'name': 'org.test.first', 'id': 'uid1'};
  const second = {'label': 'Second', 'name': 'org.test.second', 'id': 'uid2'};
  const initial = {
    'mode': 'only',
    'apps': [first, second],
    'selected': ['org.test.first'],
  };
  final writes = <Object?>[];
  late Future<Object?> Function() inventory;
  bool rejectSave = false;

  setUp(() {
    inventory = () async => initial;
    rejectSave = false;
    writes.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') return inventory();
      expect(call.method, 'save');
      writes.add(call.arguments);
      if (rejectSave) throw PlatformException(code: 'invalid');
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> start(WidgetTester t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(412, 900);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: const Scaffold(),
        initialRoute: '/apps',
        routes: {'/apps': (_) => const MobileAppScope()},
      ),
    );
    await t.pumpAndSettle();
  }

  final refresh = find.byTooltip('Обновить список');
  final save = find.text('Сохранить');
  final other = find.byKey(const ValueKey('org.test.second'));
  bool canSave(WidgetTester t) =>
      t.widget<FilledButton>(find.byType(FilledButton)).onPressed != null;

  testWidgets('Double retry starts one request after inventory failure', (
    t,
  ) async {
    final result = Completer<Object?>();
    var calls = 0;
    inventory = () async {
      if (++calls == 1) {
        throw PlatformException(code: 'unavailable', message: 'private');
      }
      return result.future;
    };
    await start(t);
    expect(find.textContaining('private'), findsNothing);
    await t.tap(find.text('Повторить'));
    await t.tap(find.text('Повторить'));
    await t.pump();
    expect(calls, 2);
    result.complete(initial);
    await t.pumpAndSettle();
    expect(find.text('Выбрано 1 из 128'), findsOneWidget);
    expect(writes, isEmpty);
  });

  testWidgets('An incomplete inventory cannot save a subset of the policy', (
    t,
  ) async {
    inventory = () async => {
      ...initial,
      'selected': ['org.test.first', 'org.test.gone'],
    };
    await start(t);
    expect(find.text('Повторить'), findsOneWidget);
    expect(save, findsNothing);
    inventory = () async => initial;
    await t.tap(find.text('Повторить'));
    await t.pumpAndSettle();
    expect(find.text('Выбрано 1 из 128'), findsOneWidget);
    expect(writes, isEmpty);
  });

  testWidgets('A refresh can recover an unreadable saved choice', (t) async {
    inventory = () async => {
      ...initial,
      'mode': 'invalid',
      'selected': <String>[],
    };
    await start(t);
    expect(canSave(t), isFalse);
    inventory = () async => initial;
    await t.tap(refresh);
    await t.pumpAndSettle();
    expect(find.text('Выбрано 1 из 128'), findsOneWidget);
    expect(canSave(t), isTrue);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.byType(MobileAppScope), findsNothing);
    expect(writes, isEmpty);
  });

  testWidgets('Refreshing cannot race a save or restore the old mode', (
    t,
  ) async {
    await start(t);
    await t.tap(find.byType(DropdownButtonFormField<String>));
    await t.pumpAndSettle();
    await t.tap(find.text('Все, кроме выбранных').last);
    await t.pumpAndSettle();
    await t.tap(other);
    await t.pumpAndSettle();

    final result = Completer<Object?>();
    inventory = () => result.future;
    await t.tap(refresh);
    await t.tap(save);
    await t.pump();
    expect(writes, isEmpty);
    expect(canSave(t), isFalse);
    result.complete(initial);
    await t.pumpAndSettle();
    await t.tap(save);
    await t.pumpAndSettle();
    expect(writes, [
      {
        'mode': 'except',
        'identities': {'org.test.second': 'uid2'},
      },
    ]);
  });

  for (final replaced in [false, true]) {
    testWidgets('Refresh keeps drafts but requires review of a '
        '${replaced ? 'replaced' : 'removed'} package after save refusal', (
      t,
    ) async {
      await start(t);
      await t.tap(other);
      await t.pumpAndSettle();
      rejectSave = true;
      await t.tap(save);
      await t.pumpAndSettle();
      expect(writes, hasLength(1));
      expect(canSave(t), isFalse);

      inventory = () async => throw PlatformException(code: 'unavailable');
      await t.tap(refresh);
      await t.pumpAndSettle();
      expect(find.textContaining('Не удалось'), findsOneWidget);
      expect(t.widget<CheckboxListTile>(other).value, isTrue);
      expect(canSave(t), isFalse);

      inventory = () async => {
        'mode': 'invalid',
        'selected': <String>[],
        'apps': [
          if (replaced) {...first, 'id': 'uid3'},
          second,
        ],
      };
      await t.tap(refresh);
      await t.pumpAndSettle();
      expect(t.widget<CheckboxListTile>(other).value, isTrue);
      expect(canSave(t), isFalse);
      expect(find.text('org.test.first'), findsOneWidget);
      expect(find.textContaining('Снимите отметки'), findsOneWidget);
      expect(writes, hasLength(1));
      await t.tap(find.byTooltip('Снять отметку'));
      await t.pumpAndSettle();
      expect(canSave(t), isTrue);
      if (replaced) {
        expect(
          t
              .widget<CheckboxListTile>(
                find.byKey(const ValueKey('org.test.first')),
              )
              .value,
          isFalse,
        );
        await t.tap(find.text('org.test.first'));
        await t.pumpAndSettle();
      }
      rejectSave = false;
      await t.tap(save);
      await t.pumpAndSettle();
      expect(writes.last, {
        'mode': 'only',
        'identities': {
          if (replaced) 'org.test.first': 'uid3',
          'org.test.second': 'uid2',
        },
      });
      expect(find.byType(MobileAppScope), findsNothing);
    });
  }
}
