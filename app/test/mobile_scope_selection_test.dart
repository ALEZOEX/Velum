import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  testWidgets('Review exceptions and missing packages on a narrow screen', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 700);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    const channel = MethodChannel('app.velum/apps');
    final messenger = t.binding.defaultBinaryMessenger;
    var missing = false;
    final writes = <Object?>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') {
        return {
          'mode': missing ? 'invalid' : 'except',
          'selected': missing ? <String>[] : ['org.app1', 'org.app2'],
          'apps': [
            for (var i = missing ? 3 : 1; i <= 200; i++)
              {
                'label': i >= 199 ? 'Chat' : 'App $i',
                'name': 'org.app$i',
                'id': 'uid$i',
              },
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

    Future<void> tap(Finder target) async {
      if (target.hitTestable().evaluate().isEmpty) {
        await Scrollable.ensureVisible(t.element(target), alignment: .55);
        await t.pumpAndSettle();
      }
      await t.tap(target);
      await t.pumpAndSettle();
    }

    Future<void> search(String text) async {
      if (find.byType(TextField).hitTestable().evaluate().isEmpty) {
        await t.drag(find.byType(CustomScrollView), const Offset(0, -2500));
        await t.pumpAndSettle();
      }
      await t.enterText(find.byType(TextField), text);
      await t.pumpAndSettle();
    }

    final target = find.byKey(const ValueKey('org.app200'));
    await search('Chat');
    expect(find.text('org.app199'), findsOneWidget);
    expect(find.text('org.app200'), findsOneWidget);
    await search('ORG.APP200');
    await tap(target);
    expect(t.widget<CheckboxListTile>(target).value, isTrue);
    await tap(find.byTooltip('Показать выбранные'));
    await search('Chat');
    expect(find.text('org.app199'), findsNothing);
    missing = true;
    await tap(find.byTooltip('Обновить список'));
    expect(find.byTooltip('Снять отметку'), findsNothing);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await tap(find.byType(FilterChip));
    expect(target, findsNothing);
    await search('org.app2');
    expect(find.text('org.app1'), findsNothing);
    await tap(find.byTooltip('Снять отметку'));
    await tap(find.byTooltip('Очистить поиск'));
    expect(find.text('org.app1'), findsOneWidget);
    missing = false;
    await tap(find.byTooltip('Обновить список'));
    expect(find.byType(FilterChip), findsNothing);
    await search('200');
    expect(t.widget<CheckboxListTile>(target).value, isTrue);
    await tap(target);
    await tap(find.text('Сохранить'));
    expect(writes, [
      {
        'mode': 'except',
        'identities': {'org.app1': 'uid1'},
      },
    ]);
  });
}
