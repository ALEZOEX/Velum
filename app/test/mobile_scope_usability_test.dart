import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/apps');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final writes = <Object?>[];
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    writes.clear();
  });

  String package(int index) => 'org.app${index.toString().padLeft(3, '0')}';
  Finder tile(int index) => find.byKey(ValueKey(package(index)));

  Future<void> start(
    WidgetTester t, {
    List<int> checked = const [0, 1],
    int count = 3,
    Size size = const Size(412, 900),
    double scale = 1,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') {
        return {
          'mode': 'only',
          'selected': checked.map(package).toList(),
          'apps': [
            for (var i = 0; i < count; i++)
              {'label': 'App $i', 'name': package(i), 'id': 'uid-$i'},
          ],
        };
      }
      expect(call.method, 'save');
      writes.add(call.arguments);
      return null;
    });
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<bool>(builder: (_) => const MobileAppScope()),
              ),
              child: const Text('Настройки'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Настройки'));
    await t.pumpAndSettle();
  }

  Future<void> choose(WidgetTester t, String label) async {
    final dropdown = find.byType(DropdownButtonFormField<String>);
    await t.ensureVisible(dropdown);
    await t.pumpAndSettle();
    await t.tap(dropdown);
    await t.pumpAndSettle();
    await t.tap(find.text(label).last);
    await t.pumpAndSettle();
  }

  Future<void> tapRow(WidgetTester t, int index) async {
    await Scrollable.ensureVisible(t.element(tile(index)), alignment: .5);
    await t.pumpAndSettle();
    await t.tap(tile(index));
    await t.pumpAndSettle();
  }

  testWidgets('Review reveals hidden selections and save includes them', (
    t,
  ) async {
    await start(t);
    expect(find.textContaining('Lockdown'), findsOneWidget);
    expect(find.textContaining('без правил и DNS Velum'), findsOneWidget);
    await t.enterText(find.byType(TextField), ' APP002 ');
    await t.pumpAndSettle();
    await tapRow(t, 2);
    expect(find.text('Выбрано 3 из 128'), findsOneWidget);
    expect(
      find.textContaining('Скрыто выбранных приложений — 2'),
      findsOneWidget,
    );
    await t.tap(find.text('Показать выбранные'));
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    expect(find.textContaining('Скрыто выбранных'), findsNothing);
    expect(tile(0), findsOneWidget);
    expect(tile(1), findsOneWidget);
    await t.enterText(find.byType(TextField), 'app001');
    await t.pumpAndSettle();
    expect(tile(0), findsNothing);
    await t.tap(find.text('Сохранить'));
    await t.pumpAndSettle();
    expect(writes, [
      {
        'mode': 'only',
        'identities': {for (var i = 0; i < 3; i++) package(i): 'uid-$i'},
      },
    ]);
  });

  testWidgets(
    'Mode drafts survive switching without turning an allowlist into exceptions',
    (t) async {
      await start(t);
      await choose(t, 'Все, кроме выбранных');
      expect(
        find.textContaining('Отмеченные приложения работают вне VPN'),
        findsOneWidget,
      );
      expect(find.textContaining('Lockdown'), findsOneWidget);
      expect(find.text('Выбрано 0 из 128'), findsOneWidget);
      expect(
        t.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await tapRow(t, 2);
      await choose(t, 'Все приложения');
      expect(find.textContaining('будут очищены'), findsOneWidget);
      await choose(t, 'Только выбранные');
      expect(find.text('Выбрано 2 из 128'), findsOneWidget);
      expect(t.widget<CheckboxListTile>(tile(0)).value, isTrue);
      await choose(t, 'Все, кроме выбранных');
      expect(find.text('Выбрано 1 из 128'), findsOneWidget);
      await t.tap(find.text('Сохранить'));
      await t.pumpAndSettle();
      expect(writes, [
        {
          'mode': 'except',
          'identities': {package(2): 'uid-2'},
        },
      ]);
    },
  );

  testWidgets('Back protects edits and a cancelled discard keeps the draft', (
    t,
  ) async {
    await start(t);
    await tapRow(t, 0);
    await t.pageBack();
    await t.pumpAndSettle();
    await t.tap(find.text('Продолжить выбор'));
    await t.pumpAndSettle();
    expect(t.widget<CheckboxListTile>(tile(0)).value, isFalse);
    await t.pageBack();
    await t.pumpAndSettle();
    await t.tap(find.text('Выйти'));
    await t.pumpAndSettle();
    expect(find.text('Настройки'), findsOneWidget);
    expect(writes, isEmpty);
  });

  testWidgets(
    'Empty selected filter can be reset and reverting avoids a discard prompt',
    (t) async {
      await start(t, checked: [0]);
      await t.tap(find.text('Показать выбранные'));
      await t.pumpAndSettle();
      expect(tile(1), findsNothing);
      await tapRow(t, 0);
      expect(find.text('Нет выбранных приложений'), findsOneWidget);
      await t.tap(find.text('Сбросить фильтры'));
      await t.pumpAndSettle();
      await tapRow(t, 0);
      await t.pageBack();
      await t.pumpAndSettle();
      expect(find.text('Настройки'), findsOneWidget);
      expect(writes, isEmpty);
    },
  );

  testWidgets('Search stays reachable deep in a long list at large text size', (
    t,
  ) async {
    await start(t, count: 250, size: const Size(320, 568), scale: 2);
    await t.drag(find.byType(CustomScrollView), const Offset(0, -2500));
    await t.pumpAndSettle();
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(tile(249), findsNothing);
    await t.enterText(find.byType(TextField), 'app249');
    await t.pumpAndSettle();
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(find.byTooltip('Показать выбранные').hitTestable(), findsOneWidget);
    expect(tile(249).hitTestable(), findsOneWidget);
    await t.tap(tile(249));
    await t.pumpAndSettle();
    expect(t.widget<CheckboxListTile>(tile(249)).value, isTrue);
    await t.tap(find.byTooltip('Показать выбранные'));
    await t.pumpAndSettle();
    expect(
      find.byTooltip('Показать все приложения').hitTestable(),
      findsOneWidget,
    );
    expect(tile(0).hitTestable(), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'The limit blocks new choices but permits removing an existing one',
    (t) async {
      await start(t, count: 129, checked: List.generate(128, (i) => i));
      await t.enterText(find.byType(TextField), 'app128');
      await t.pumpAndSettle();
      expect(
        find.textContaining('сначала снимите одну отметку'),
        findsOneWidget,
      );
      expect(t.widget<CheckboxListTile>(tile(128)).onChanged, isNull);
      await t.enterText(find.byType(TextField), 'app000');
      await t.pumpAndSettle();
      await tapRow(t, 0);
      await t.enterText(find.byType(TextField), 'app128');
      await t.pumpAndSettle();
      await tapRow(t, 128);
      expect(find.text('Выбрано 128 из 128'), findsOneWidget);
      expect(writes, isEmpty);
    },
  );
}
