import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  testWidgets('Search above the keyboard and save a filtered mode draft', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 568);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    const channel = MethodChannel('app.velum/apps');
    final messenger = t.binding.defaultBinaryMessenger;
    final writes = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') {
        return {
          'mode': 'only',
          'selected': ['org.one'],
          'apps': [
            {'name': 'org.one', 'label': 'Mail', 'id': 'uid1'},
            {'name': 'org.two', 'label': 'Chat', 'id': 'uid2'},
            {'name': 'org.three', 'label': 'Maps', 'id': 'uid3'},
          ],
        };
      }
      expect(call.method, 'save');
      writes.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(const MaterialApp(home: MobileAppScope()));
    await t.pumpAndSettle();
    final field = find.byType(TextField);
    final list = find.byType(CustomScrollView);
    await t.drag(list, const Offset(0, -1800));
    await t.pumpAndSettle();
    await t.tap(field);
    t.view.viewInsets = const FakeViewPadding(bottom: 280);
    await t.pumpAndSettle();
    await t.enterText(field, ' cHAT ');
    await t.pumpAndSettle();
    final chat = find.byKey(const ValueKey('org.two'));
    expect(field.hitTestable(), findsOneWidget);
    expect(chat.hitTestable(), findsOneWidget);
    await t.tap(chat);
    await t.pumpAndSettle();
    expect(t.widget<CheckboxListTile>(chat).value, isTrue);
    await t.enterText(field, 'ORG.THREE');
    await t.pumpAndSettle();
    final maps = find.byKey(const ValueKey('org.three'));
    expect(maps.hitTestable(), findsOneWidget);
    await t.tap(maps);
    await t.pumpAndSettle();
    await t.testTextInput.receiveAction(TextInputAction.search);
    t.view.resetViewInsets();
    await t.pumpAndSettle();
    expect(find.textContaining('Скрыто 2'), findsOneWidget);

    Future<void> mode(String label) async {
      await t.drag(list, const Offset(0, 1800));
      await t.pumpAndSettle();
      await t.tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      await t.tap(find.text(label).last);
      await t.pumpAndSettle();
    }

    await mode('Все, кроме выбранных');
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await mode('Только выбранные');
    await t.drag(list, const Offset(0, -1800));
    await t.pumpAndSettle();
    await t.enterText(field, 'Mail');
    await t.pumpAndSettle();
    expect(find.textContaining('Скрыто 2'), findsOneWidget);
    await t.tap(find.text('Сохранить'));
    await t.pumpAndSettle();
    expect(writes, [
      {
        'mode': 'only',
        'identities': {
          'org.one': 'uid1',
          'org.two': 'uid2',
          'org.three': 'uid3',
        },
      },
    ]);
  });
}
