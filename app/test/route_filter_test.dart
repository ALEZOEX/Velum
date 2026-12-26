import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_rules.dart';

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused'));
  _Client.android()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected command'),
      );

  int writes = 0;

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    writes++;
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  late _Client client;

  Future<void> mount(
    WidgetTester tester,
    List<RouteRule> rules, {
    bool phone = false,
    double? scale,
  }) async {
    client = phone ? _Client.android() : _Client();
    client.state = 'disconnected';
    client.settings = {
      ...client.settings,
      'routeMode': 'rules',
      'rules': rules,
    };
    addTearDown(client.dispose);
    tester.view.physicalSize = phone
        ? const Size(320, 568)
        : const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue =
        scale ?? (phone ? 1.75 : 1);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> search(WidgetTester tester, String query) async {
    final field = find.byType(TextField);
    await tester.ensureVisible(field);
    await tester.enterText(field, query);
    await tester.pumpAndSettle();
  }

  Future<void> filter(WidgetTester tester, String label) async {
    await tap(tester, find.byTooltip('Фильтр по действию'));
    await tap(tester, find.widgetWithText(CheckedPopupMenuItem<String>, label));
  }

  for (final phone in [false, true]) {
    testWidgets(
      'edit the original last row through both filters (phone $phone)',
      (tester) async {
        final rules = [
          {'type': 'domain', 'action': 'direct', 'value': 'example.org'},
          for (var i = 2; i < 499; i++)
            {'type': 'domain', 'action': 'proxy', 'value': 'host$i.invalid'},
          {'type': 'domain', 'action': 'block', 'value': 'api2.example.org'},
          {
            'type': 'domainExact',
            'action': 'proxy',
            'value': 'api.example.org',
          },
        ];
        await mount(tester, rules, phone: phone);
        await search(tester, ' API ');
        expect(find.text('Найдено 2 из 500'), findsOneWidget);
        await filter(tester, 'Через прокси');
        expect(find.text('Найдено 1 из 500 · Через прокси'), findsOneWidget);
        final edit = find.byTooltip('Изменить правило №500');
        await tester.scrollUntilVisible(
          edit,
          150,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          find.textContaining('Раньше совпадёт правило №1 · Напрямую'),
          findsOneWidget,
        );
        expect(find.byTooltip('Изменить правило №499'), findsNothing);
        final up = find.widgetWithIcon(IconButton, Icons.arrow_upward);
        expect(tester.widget<IconButton>(up).onPressed, isNull);
        expect(client.writes, 0);
        await tap(tester, edit);
        final field = find.byKey(const ValueKey('Точный домен'));
        await tester.ensureVisible(field);
        await tester.enterText(field, 'other.example.org');
        await tester.pumpAndSettle();
        await tap(tester, find.text('Сохранить'));
        expect(client.writes, 1);
        expect(client.settings['rules'], [
          ...rules.take(499),
          {...rules.last, 'value': 'other.example.org'},
        ]);
        expect(find.text('Найдено 0 из 500 · Через прокси'), findsOneWidget);
        await tap(tester, find.text('Сбросить фильтры'));
        expect(find.text('Правила · 500'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('move a filtered Android rule across the entire profile', (
    tester,
  ) async {
    const target = {
      'type': 'domainExact',
      'action': 'proxy',
      'value': 'api.example.org',
    };
    final others = [
      {'type': 'domain', 'action': 'direct', 'value': 'example.org'},
      for (var i = 1; i < 499; i++)
        {'type': 'domain', 'action': 'block', 'value': 'api$i.invalid'},
    ];
    final rules = [...others.take(250), target, ...others.skip(250)];
    await mount(tester, rules, phone: true, scale: 1.3);
    await search(tester, 'api');
    await filter(tester, 'Через прокси');
    final move = find.byTooltip('Переместить правило №251');
    await tester.scrollUntilVisible(
      move,
      150,
      scrollable: find.byType(Scrollable).first,
    );
    await tap(tester, move);
    expect(find.textContaining('во всём списке (1–500)'), findsOneWidget);
    await tap(tester, find.text('Отмена'));
    expect(client.writes, 0);
    expect(client.settings['rules'], rules);
    await tap(tester, move);
    await tap(tester, find.text('В начало списка'));
    expect(client.settings['rules'], [target, ...others]);
    expect(client.writes, 1);
    expect(find.textContaining('Не сработает'), findsNothing);
    await tap(tester, find.byTooltip('Переместить правило №1'));
    expect(find.text('В начало списка'), findsNothing);
    await tap(tester, find.text('В конец списка'));
    expect(client.settings['rules'], [...others, target]);
    expect(client.writes, 2);
    expect(find.text('Найдено 1 из 500 · Через прокси'), findsOneWidget);
    expect(
      find.textContaining('Раньше совпадёт правило №1 · Напрямую'),
      findsOneWidget,
    );
    await tap(tester, find.byTooltip('Переместить правило №500'));
    expect(find.text('В конец списка'), findsNothing);
    await tap(tester, find.text('Отмена'));
    expect(client.writes, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a move cannot overwrite changes made while choosing a position',
    (tester) async {
      const rules = [
        {'type': 'domain', 'action': 'direct', 'value': 'example.org'},
        {'type': 'domain', 'action': 'block', 'value': 'example.net'},
        {'type': 'domain', 'action': 'proxy', 'value': 'example.com'},
      ];
      await mount(tester, rules);
      for (final (index, label) in [
        'Напрямую',
        'Блокировать',
        'Через прокси',
      ].indexed) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey(index)),
            matching: find.text(label),
          ),
          findsOneWidget,
        );
      }
      await tap(tester, find.byTooltip('Переместить правило №2'));
      final replacement = [rules.last, rules.first];
      await client.saveSettings({'rules': replacement});
      await tester.pumpAndSettle();
      await tap(tester, find.text('В начало списка'));
      expect(client.writes, 1);
      expect(client.settings['rules'], replacement);
      expect(find.textContaining('Настройки изменились'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('action searches hide invalid values and keep deletion scoped', (
    tester,
  ) async {
    const rules = [
      {
        'type': 'domain',
        'action': 'direct',
        'value': 'https://private.invalid',
      },
      {'type': 'cidr', 'action': 'block', 'value': '192.0.2.0/24'},
      {'type': 'domain', 'action': 'proxy', 'value': 'example.org'},
    ];
    await mount(tester, rules);
    await search(tester, 'private');
    expect(find.text('Найдено 0 из 3'), findsOneWidget);
    for (final (i, row) in rules.indexed) {
      await search(tester, row['action']!.toUpperCase());
      expect(find.text('Найдено 1 из 3'), findsOneWidget);
      expect(find.byTooltip('Изменить правило №${i + 1}'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
    }
    await tap(tester, find.byTooltip('Очистить поиск'));
    await filter(tester, 'Блокировать');
    await tap(tester, find.byTooltip('Удалить правило №2'));
    expect(find.text('Удалить правило №2?'), findsOneWidget);
    await tap(tester, find.text('Удалить'));
    expect(client.settings['rules'], [rules.first, rules.last]);
    expect(client.writes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a profile switch clears both filters', (tester) async {
    await mount(tester, const [
      {'type': 'domain', 'action': 'direct', 'value': 'example.org'},
      {'type': 'domain', 'action': 'block', 'value': 'example.net'},
    ]);
    await client.saveSettings({
      'routeProfiles': [
        {
          'name': 'Работа',
          'routeMode': 'rules',
          'rules': [
            {'type': 'ip', 'action': 'proxy', 'value': '192.0.2.1'},
          ],
        },
      ],
    });
    await tester.pumpAndSettle();
    await search(tester, 'example');
    await filter(tester, 'Напрямую');
    expect(find.text('Найдено 1 из 2 · Напрямую'), findsOneWidget);
    await tap(tester, find.text('Основной'));
    await tap(tester, find.text('Работа'));
    expect(find.text('Правила · 1'), findsOneWidget);
    expect(find.text('Сбросить фильтры'), findsNothing);
    expect(find.text('192.0.2.1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
