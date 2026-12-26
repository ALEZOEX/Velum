import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_logs.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

void main() {
  setUpAll(() async {
    await (FontLoader('ArenaSans')
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Bold.ttf')))
        .load();
  });

  final search = find.descendant(
    of: find.byType(ArenaLogs),
    matching: find.byType(TextField),
  );
  String output(WidgetTester tester) => tester
      .widget<SelectableText>(
        find.descendant(
          of: find.byType(ArenaLogs),
          matching: find.byType(SelectableText),
        ),
      )
      .data!;

  late VelumClient client;
  late List<Map<String, dynamic>> rows;

  setUp(() {
    rows = [
      {'level': 'info', 'message': 'Узел готов', 'extra': 'hidden-value'},
      {'level': 'ERROR', 'message': 'Узел [A] недоступен'},
      {'level': 'warn', 'message': 'Узел [A] перегружен'},
      {'level': 'info', 'message': '+0300 2026-01-02 12:00:00 WARN timeout'},
      {'level': 'info', 'message': '2026/01/02 12:00:01 [Warning] retry'},
      {'level': 'info', 'message': 'ignore warning text'},
    ];
    final directory = Directory.systemTemp.createTempSync('velum-logs-');
    addTearDown(() => directory.delete(recursive: true));
    client = VelumClient(
      directory: directory,
      daemonRequest: (method, body) async {
        expect(method, 'logs');
        return {'entries': rows};
      },
    );
    addTearDown(client.dispose);
  });

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    // The server list also binds Ctrl+F when its route is current.
    await tap(tester, find.byKey(const ValueKey('nav-1')));
    await tap(tester, find.byKey(const ValueKey('nav-4')));
  }

  testWidgets(
    'log filters combine, follow refresh and reset in a narrow window',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await mount(tester);
      await tap(tester, find.text('Предупреждения'));
      expect(output(tester).split('\n'), hasLength(3));
      expect(output(tester), contains('WARN timeout'));
      expect(output(tester), contains('[Warning] retry'));
      expect(output(tester), isNot(contains('ignore warning text')));

      await tester.enterText(search, '  УЗЕЛ [a] ');
      await tester.pumpAndSettle();
      expect(output(tester), contains('перегружен'));
      expect(output(tester), isNot(contains('недоступен')));
      await tap(tester, find.text('Ошибки'));
      expect(find.text('2 из 6'), findsOneWidget);
      expect(output(tester), contains('недоступен'));
      expect(output(tester), contains('перегружен'));
      expect(client.logs, hasLength(6));
      await tap(tester, find.text('Предупреждения'));
      expect(output(tester), contains('недоступен'));
      expect(output(tester), isNot(contains('перегружен')));

      rows = [
        {'level': 'fatal', 'message': 'Узел [A] остановлен'},
        {'level': 'info', 'message': 'Узел [A] запущен'},
      ];
      await client.refreshLogs();
      await tester.pumpAndSettle();
      expect(find.text('1 из 2'), findsOneWidget);
      expect(output(tester), endsWith('Узел [A] остановлен'));
      expect(output(tester), isNot(contains('перегружен')));
      await tap(tester, find.byTooltip('Сбросить поиск и фильтры'));
      expect(tester.widget<TextField>(search).controller!.text, isEmpty);
      expect(output(tester), contains('Узел [A] запущен'));
      expect(client.logs, hasLength(2));
      await tap(tester, find.text('Очистить'));
      expect(client.logs, isEmpty);
      expect(output(tester), startsWith('Журнал пуст'));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Ctrl+F targets this dialog and the search stays local to logs', (
    tester,
  ) async {
    await mount(tester);
    Future<void> focus() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    }

    await focus();
    await tester.enterText(search, 'hidden-value');
    await tester.pumpAndSettle();
    expect(output(tester), equals('Нет подходящих записей'));
    await focus();
    expect(
      tester.widget<TextField>(search).controller!.selection,
      const TextSelection(baseOffset: 0, extentOffset: 12),
    );

    await tap(tester, find.text('settings.json'));
    expect(search, findsNothing);
    expect(output(tester), contains('"themeId"'));
    expect(output(tester), isNot(contains('hidden-value')));
    await tap(tester, find.text('Журнал sing-box'));
    expect(output(tester), equals('Нет подходящих записей'));
    await tap(tester, find.byTooltip('Закрыть журнал'));
    await tap(tester, find.byKey(const ValueKey('nav-4')));
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);
    expect(output(tester), contains('Узел готов'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
