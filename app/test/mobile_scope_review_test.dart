import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  const channel = MethodChannel('app.velum/apps');
  var missing = false;
  final writes = <Object?>[];
  Future<void> start(WidgetTester t, {double scale = 1}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 568);
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final messenger = t.binding.defaultBinaryMessenger;
    missing = false;
    writes.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') {
        return {
          'mode': missing ? 'invalid' : 'except',
          'selected': missing ? <String>[] : ['org.old'],
          'apps': [
            if (!missing) {'label': 'Game', 'name': 'org.old', 'id': '1:first'},
            {'label': 'Game', 'name': 'org.new', 'id': '2:second'},
          ],
        };
      }
      expect(call.method, 'save');
      writes.add(call.arguments);
      throw PlatformException(code: 'active');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<bool>(builder: (_) => const MobileAppScope()),
              ),
              child: const Text('Открыть'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Открыть'));
    await t.pumpAndSettle();
  }

  Future<void> revealReviewRow(WidgetTester t, Finder target) async {
    final list = find
        .descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(Scrollable),
        )
        .first;
    await t.scrollUntilVisible(target, 120, scrollable: list, maxScrolls: 15);
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    if (target.evaluate().isEmpty &&
        find.byType(BottomSheet).evaluate().isNotEmpty) {
      await revealReviewRow(t, target);
    }
    if (target.hitTestable().evaluate().isEmpty) {
      await Scrollable.ensureVisible(t.element(target), alignment: .5);
      await t.pumpAndSettle();
    }
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets(
    'Review ignores search and back preserves edits after a refused save',
    (t) async {
      await start(t, scale: 2);
      await t.drag(find.byType(CustomScrollView), const Offset(0, -2000));
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), 'org.new');
      await t.pumpAndSettle();
      await tap(t, find.byKey(const ValueKey('org.new')));
      await t.enterText(find.byType(TextField), 'org.old');
      await t.pumpAndSettle();
      await tap(t, find.text('Сохранить'));
      expect(writes.single, {
        'mode': 'except',
        'identities': {'org.old': '1:first', 'org.new': '2:second'},
      });
      await tap(t, find.byTooltip('Проверить изменения. Вне VPN: 2'));
      await revealReviewRow(t, find.text('org.new'));
      expect(find.text('org.new').hitTestable(), findsOneWidget);
      expect(find.text('Поставлены отметки'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        'org.old',
      );
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await tap(t, find.text('Продолжить выбор'));
      await tap(t, find.byTooltip('Проверить изменения. Вне VPN: 2'));
      await tap(t, find.text('Сбросить правки'));
      expect(find.byTooltip('Проверить изменения. Вне VPN: 1'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Открыть'), findsOneWidget);
      expect(writes, hasLength(1));
    },
  );

  testWidgets(
    'Switching scope shows both lists and reset keeps a missing package blocked',
    (t) async {
      await start(t);
      await tap(t, find.byType(DropdownButtonFormField<String>));
      await tap(t, find.text('Только выбранные').last);
      await t.drag(find.byType(CustomScrollView), const Offset(0, -1500));
      await t.pumpAndSettle();
      await tap(t, find.byKey(const ValueKey('org.new')));
      missing = true;
      await tap(t, find.byTooltip('Обновить список'));
      await tap(t, find.text('Через VPN: 1'));
      for (final name in ['org.old', 'org.new']) {
        expect(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text(name),
          ),
          findsOneWidget,
        );
      }
      await tap(t, find.text('Сбросить правки'));
      expect(find.text('Все, кроме выбранных'), findsOneWidget);
      expect(find.text('Вне VPN: 1'), findsOneWidget);
      expect(
        t.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      expect(find.textContaining('Снимите отметки'), findsOneWidget);
      expect(writes, isEmpty);
    },
  );
}
