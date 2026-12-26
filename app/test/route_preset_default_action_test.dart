import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_preset.dart';
import 'package:velum/route_profiles.dart';

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused'));

  int saves = 0;

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    saves++;
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  Future<void> mount(WidgetTester tester, _Client client) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
  }

  Future<void> tapVisible(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  test('switch warning follows the terminal rules even after a rename', () {
    final rules = RoutePreset.only.expand('192.0.2.1');
    const warning = 'трафик TCP и UDP пойдёт напрямую';
    expect(
      routeImpact(RouteProfile('VPN', 'rules', rules), ''),
      contains(warning),
    );
    expect(
      routeImpact(RouteProfile('VPN', 'global', rules), ''),
      isNot(contains(warning)),
    );
    rules.last['action'] = 'proxy';
    expect(
      routeImpact(RouteProfile('VPN', 'rules', rules), ''),
      isNot(contains(warning)),
    );
  });

  test('both transport defaults must be direct in first-match order', () {
    final rules = RoutePreset.only.expand('192.0.2.1');
    rules.insert(2, {
      'type': 'domain',
      'value': 'example.org',
      'action': 'block',
    });
    expect(hasDirectFallback(rules), isTrue);
    rules.insert(0, {'type': 'protocol', 'value': 'udp', 'action': 'block'});
    expect(hasDirectFallback(rules), isFalse);
  });

  testWidgets('deleting the last proxy warns only with a direct fallback', (
    tester,
  ) async {
    final client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    final rules = RoutePreset.only.expand('192.0.2.1,192.0.2.2');
    client.settings = {
      ...client.settings,
      'routeMode': 'rules',
      'rules': rules,
    };
    await mount(tester, client);
    Future<void> tap(Finder target) => tapVisible(tester, target);

    final remove = find.byTooltip('Удалить правило №1');
    final warning = find.textContaining('Правил для прокси не останется');
    await tap(remove);
    expect(warning, findsNothing);
    await tap(find.text('Удалить'));
    await tap(remove);
    expect(warning, findsOneWidget);
    expect(
      find.textContaining('трафик TCP и UDP пойдёт напрямую'),
      findsOneWidget,
    );
    await tap(find.text('Отмена'));
    expect(client.saves, 1);
    expect(client.settings['rules'].first['value'], '192.0.2.2');

    await tap(find.byTooltip('Удалить правило №2'));
    expect(warning, findsNothing);
    await tap(find.text('Удалить'));
    await tap(remove);
    expect(warning, findsNothing);
    await tap(find.text('Отмена'));
  });

  testWidgets(
    'presets show their fallback before saving and reject empty selections',
    (tester) async {
      final client = _Client()..state = 'disconnected';
      addTearDown(client.dispose);
      await mount(tester, client);
      Future<void> choose(String label) =>
          tapVisible(tester, find.text(label).last);
      final field = find.byKey(const ValueKey('Ресурсы'));

      await choose('Готовые режимы');
      await choose('Только выбранные через VPN');
      await tester.enterText(field, ' , ,\n ');
      await choose('Продолжить');
      expect(find.textContaining('Укажите от 1'), findsOneWidget);
      expect(client.saves, 0);
      await choose('Отмена');

      for (final (label, fallback, actions) in [
        ('Выбранные напрямую', 'через VPN', ['direct', 'proxy', 'proxy']),
        (
          'Только выбранные через VPN',
          'напрямую',
          ['proxy', 'direct', 'direct'],
        ),
      ]) {
        await choose('Готовые режимы');
        await choose(label);
        await tester.enterText(field, '192.0.2.1');
        await choose('Продолжить');
        expect(
          find.textContaining('Остальной трафик TCP и UDP пойдёт $fallback'),
          findsOneWidget,
        );
        expect(find.textContaining('раскрыть ваш IP'), findsOneWidget);
        await choose('Сохранить');
        final rules = client.settings['rules'] as List;
        expect(rules.map((r) => r['value']), ['192.0.2.1', 'tcp', 'udp']);
        expect(rules.map((r) => r['action']), actions);
      }
      expect(client.saves, 2);
    },
  );
}
