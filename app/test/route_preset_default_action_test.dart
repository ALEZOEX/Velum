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

  testWidgets(
    'presets show their fallback before saving and reject empty selections',
    (tester) async {
      final client = _Client()..state = 'disconnected';
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );

      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      Future<void> choose(String label) => tap(find.text(label).last);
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
