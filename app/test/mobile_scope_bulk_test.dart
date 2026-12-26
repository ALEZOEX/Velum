import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/apps');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const hidden = {'name': 'org.mail', 'label': 'Mail', 'id': '10001:mail'};
  const first = {'name': 'org.a', 'label': 'Chat', 'id': '10002:one'};
  const second = {'name': 'org.b', 'label': 'Chat', 'id': '10003:two'};
  final writes = <Object?>[];
  late List<Map<String, String>> apps;
  late List<String> checked;

  setUp(() {
    apps = [hidden, first, second];
    checked = ['org.mail'];
    writes.clear();
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> start(
    WidgetTester t, {
    String mode = 'only',
    bool compact = false,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = compact ? const Size(320, 568) : const Size(412, 900);
    t.platformDispatcher.textScaleFactorTestValue = compact ? 2 : 1;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') {
        return {'mode': mode, 'apps': apps, 'selected': checked};
      }
      expect(call.method, 'save');
      writes.add(call.arguments);
      return null;
    });
    await t.pumpWidget(
      MaterialApp(
        home: const Scaffold(),
        initialRoute: '/apps',
        routes: {'/apps': (_) => const MobileAppScope()},
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> search(WidgetTester t, String value) async {
    await t.enterText(find.byType(TextField), value);
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    expect(finder.hitTestable(), findsOneWidget);
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  final select = find.text('Выбрать все');
  final clear = find.text('Снять отметки');
  final save = find.text('Сохранить');

  testWidgets('Only removes matched checks, including in selected-only view', (
    t,
  ) async {
    checked.add('org.a');
    await start(t);
    await search(t, ' CHAT ');
    await tap(t, select);
    expect(find.textContaining('будут использовать VPN'), findsOneWidget);
    await tap(t, find.text('Выбрать'));
    expect(find.text('Выбрано 3 из 128'), findsOneWidget);
    await tap(t, find.text('Показать выбранные'));
    await search(t, 'chat');
    await tap(t, clear);
    expect(find.textContaining('окажутся вне VPN'), findsOneWidget);
    await tap(t, find.text('Снять'));
    expect(find.text('Выбрано 1 из 128'), findsOneWidget);
    expect(find.text('Скрыто выбранных приложений — 1'), findsOneWidget);
    expect(find.text('Нет подходящих приложений'), findsOneWidget);
    expect(writes, isEmpty);
    await tap(t, save);
    expect(writes, [
      {
        'mode': 'only',
        'identities': {'org.mail': '10001:mail'},
      },
    ]);
  });

  testWidgets('Exceptions require confirmation and retain exact identities', (
    t,
  ) async {
    await start(t, mode: 'except');
    await search(t, 'Chat');
    await tap(t, select);
    expect(find.textContaining('окажутся вне VPN'), findsOneWidget);
    await tap(t, find.text('Отмена'));
    expect(find.text('Выбрано 1 из 128'), findsOneWidget);
    await tap(t, select);
    await tap(t, find.text('Выбрать'));
    expect(find.text('Выбрано 3 из 128'), findsOneWidget);
    expect(writes, isEmpty);
    await tap(t, save);
    expect(writes, [
      {
        'mode': 'except',
        'identities': {
          'org.mail': '10001:mail',
          'org.a': '10002:one',
          'org.b': '10003:two',
        },
      },
    ]);
  });

  testWidgets(
    'Hidden checks count toward the limit without partial selection',
    (t) async {
      for (var i = 0; i < 126; i++) {
        apps.add({
          'name': 'org.other$i',
          'label': 'Mail',
          'id': '${10100 + i}:x',
        });
        checked.add('org.other$i');
      }
      await start(t);
      await search(t, 'Chat');
      expect(find.textContaining('уточните поиск'), findsOneWidget);
      expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, 'Выбрать все'))
            .onPressed,
        isNull,
      );
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Выбрано 127 из 128'), findsOneWidget);
      await search(t, 'org.a');
      await tap(t, select);
      await tap(t, find.text('Выбрать'));
      expect(find.text('Выбрано 128 из 128'), findsOneWidget);
      expect(writes, isEmpty);
    },
  );

  testWidgets('Bulk changes never approve a new signer on refresh', (t) async {
    await start(t);
    await search(t, 'chat');
    await tap(t, select);
    await tap(t, find.text('Выбрать'));
    apps[1] = {...first, 'id': '10002:replacement'};
    await tap(t, find.byTooltip('Обновить список'));
    expect(select, findsNothing);
    expect(clear, findsNothing);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await tap(t, find.byTooltip('Снять отметку'));
    await tap(t, save);
    expect(writes, [
      {
        'mode': 'only',
        'identities': {'org.mail': '10001:mail', 'org.b': '10003:two'},
      },
    ]);
  });

  testWidgets('New matches do not inherit an exception after refresh', (
    t,
  ) async {
    await start(t, mode: 'except');
    await search(t, 'Chat');
    await tap(t, select);
    await tap(t, find.text('Выбрать'));
    apps.add({'name': 'org.c', 'label': 'Chat', 'id': '10004:three'});
    await tap(t, find.byTooltip('Обновить список'));
    expect(find.text('Найдено 3'), findsOneWidget);
    await tap(t, select);
    expect(find.textContaining('Изменений по фильтру — 1'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(writes, isEmpty);
    await tap(t, save);
    expect(writes, [
      {
        'mode': 'except',
        'identities': {
          'org.mail': '10001:mail',
          'org.a': '10002:one',
          'org.b': '10003:two',
        },
      },
    ]);
  });

  testWidgets('Removing all matches leaves an empty draft, never all apps', (
    t,
  ) async {
    await start(t, mode: 'except');
    await tap(t, clear);
    expect(
      find.textContaining('выберите хотя бы одно приложение'),
      findsOneWidget,
    );
    await tap(t, find.text('Снять'));
    expect(find.text('Выбрано 0 из 128'), findsOneWidget);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    expect(writes, isEmpty);
  });

  testWidgets('Compact controls work at 320 dp with double text scaling', (
    t,
  ) async {
    await start(t, compact: true);
    await t.drag(find.byType(CustomScrollView), const Offset(0, -2500));
    await t.pumpAndSettle();
    await search(t, 'chat');
    await tap(t, find.byTooltip('Выбрать все найденные'));
    await tap(t, find.text('Выбрать'));
    expect(find.textContaining('Выбрано 3/128'), findsOneWidget);
    await tap(t, find.byTooltip('Снять отметки у найденных'));
    expect(find.text('Вне VPN?').hitTestable(), findsOneWidget);
    await tap(t, find.text('Снять'));
    expect(find.textContaining('Выбрано 1/128'), findsOneWidget);
    expect(t.takeException(), isNull);
    expect(writes, isEmpty);
  });
}
