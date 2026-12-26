import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  testWidgets('Quick review counts hidden exceptions and missing packages', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 700);
    t.platformDispatcher.textScaleFactorTestValue = 1.3;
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
          'selected': missing ? <String>[] : ['org.1', 'org.2'],
          'apps': [
            for (var i = missing ? 3 : 1; i <= 200; i++)
              {'label': 'App $i', 'name': 'org.$i', 'id': 'uid$i'},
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
        await Scrollable.ensureVisible(t.element(target), alignment: .6);
        await t.pumpAndSettle();
      }
      await t.tap(target);
      await t.pumpAndSettle();
    }

    Future<void> search(String query) async {
      await t.enterText(find.byType(TextField), query);
      await t.pumpAndSettle();
    }

    await t.drag(find.byType(CustomScrollView), const Offset(0, -2500));
    await t.pumpAndSettle();
    expect(find.text('Показать выбранные').hitTestable(), findsNothing);
    await tap(find.byTooltip('Перейти к выбранным приложениям'));
    expect(find.text('Найдено 2').hitTestable(), findsOneWidget);
    await tap(find.byTooltip('Сбросить фильтры'));
    await search('org.199');
    await tap(find.byKey(const ValueKey('org.199')));
    expect(find.text('Выбрано 3 из 128'), findsOneWidget);

    missing = true;
    await tap(find.byTooltip('Обновить список'));
    expect(find.text('Найдено 1'), findsOneWidget);
    await tap(find.text('Показать выбранные'));
    expect(find.text('Найдено 3'), findsOneWidget);
    final reset = find.byTooltip('Сбросить фильтры');
    expect(t.getSize(reset).shortestSide, greaterThanOrEqualTo(48));
    await tap(reset);
    expect(find.text('Найдено 200'), findsOneWidget);
    expect(find.text('Изменились или недоступны (2)'), findsOneWidget);
    await tap(find.byTooltip('Только изменившиеся и недоступные приложения'));
    expect(find.text('Найдено 2'), findsOneWidget);
    expect(find.text('Скрыто выбранных приложений — 1'), findsOneWidget);
    await search('org.199');
    expect(find.text('Найдено 0'), findsOneWidget);
    expect(find.text('Скрыто выбранных приложений — 3'), findsOneWidget);
    expect(find.text('Нет подходящих приложений'), findsOneWidget);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await search('org.2');
    expect(find.text('Найдено 1'), findsOneWidget);
    expect(find.text('Скрыто выбранных приложений — 2'), findsOneWidget);
    await tap(find.byTooltip('Снять отметку'));
    expect(writes, isEmpty);
    await tap(find.byTooltip('Очистить поиск'));
    await tap(find.byTooltip('Снять отметку'));
    await tap(find.text('Сохранить'));
    expect(writes, [
      {
        'mode': 'except',
        'identities': {'org.199': 'uid199'},
      },
    ]);
  });
}
