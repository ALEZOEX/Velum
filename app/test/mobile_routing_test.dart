import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_routing.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform request'),
      );
  bool reject = false;
  final saves = <Map<String, dynamic>>[];

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    saves.add(value);
    if (reject) throw const FormatException('Не удалось записать профиль.');
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  late _Client client;
  setUp(() {
    client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
  });

  Future<void> mount(
    WidgetTester tester, {
    bool compact = false,
    double scale = 1,
  }) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListView(
            padding: const EdgeInsets.all(20),
            children: [MobileRouting(client: client, compact: compact)],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final compact in [true, false]) {
    testWidgets(
      'long profile names keep the saved mode visible (compact $compact)',
      (tester) async {
        final name = 'Сеть ${'ш' * 59}';
        client.settings['routeProfile'] = name;
        await mount(tester, compact: compact, scale: 2);
        final labels = tester.renderObjectList<RenderParagraph>(
          find.descendant(
            of: find.byType(MobileRouting),
            matching: find.byType(RichText),
          ),
        );
        final mode = labels.singleWhere(
          (p) =>
              p.text.toPlainText().toLowerCase().contains('глобальный режим'),
        );
        expect(mode.didExceedMaxLines, isFalse);
        expect(find.textContaining(name), findsOneWidget);
        expect(find.textContaining('По умолчанию'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('the existing picker and switch update the saved summary', (
    tester,
  ) async {
    const rules = [
      {'type': 'port', 'value': '443', 'action': 'block'},
    ];
    client.settings['routeProfiles'] = [
      {'name': 'Дом', 'routeMode': 'rules', 'rules': rules},
    ];
    client.exclusions = 'local.invalid,  \n\n192.0.2.0/24, ';
    await mount(tester);
    expect(
      find.textContaining('Сохранённый профиль · Основной'),
      findsOneWidget,
    );
    expect(
      find.textContaining('По умолчанию трафик VPN идёт через прокси'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Прямые исключения (2) обходят прокси'),
      findsOneWidget,
    );
    expect(find.textContaining('local.invalid'), findsNothing);
    await tap(tester, find.text('Профили маршрутизации'));
    await tap(tester, find.text('Основной'));
    await tap(tester, find.text('Дом'));
    expect(client.saves.single['routeProfile'], 'Дом');
    await tap(tester, find.byTooltip('Назад'));
    expect(find.textContaining('Сохранённый профиль · Дом'), findsOneWidget);
    expect(find.textContaining('По правилам (1)'), findsOneWidget);
    expect(
      find.textContaining('Прямые исключения (2) проверяются после правил'),
      findsOneWidget,
    );

    await tap(tester, find.text('Профили маршрутизации'));
    await tap(tester, find.text('По правилам'));
    await tap(tester, find.byTooltip('Назад'));
    expect(client.saves, hasLength(2));
    expect(client.saves.last['routeMode'], 'global');
    expect(client.saves.last['rules'], rules);
    expect(
      find.textContaining('Глобальный режим · правила выключены (1)'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Прямые исключения (2) обходят прокси'),
      findsOneWidget,
    );
  });

  testWidgets(
    'a failed save leaves the summary unchanged and an active VPN locks editing',
    (tester) async {
      client.reject = true;
      await mount(tester);
      await tap(tester, find.text('Профили маршрутизации'));
      await tap(tester, find.text('По правилам'));
      expect(find.text('Не удалось записать профиль.'), findsOneWidget);
      await tap(tester, find.byTooltip('Назад'));
      expect(find.textContaining('Глобальный режим'), findsOneWidget);
      expect(find.textContaining('По правилам (0)'), findsNothing);
      client
        ..state = 'running'
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('следующего подключения'), findsOneWidget);
      await tap(tester, find.text('Профили маршрутизации'));
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
        isNull,
      );
      final picker = find.ancestor(
        of: find.text('Основной'),
        matching: find.byType(ListTile),
      );
      expect(tester.widget<ListTile>(picker).onTap, isNull);
      expect(client.saves, hasLength(1));
    },
  );
}
