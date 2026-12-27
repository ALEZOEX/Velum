import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_logs.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_settings.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

class _Client extends VelumClient {
  @override
  bool get supportsGuardJournal => false;

  @override
  bool get usingSubscriptionRouting => running;

  int logReads = 0;

  @override
  Future<void> refreshLogs() async {
    logReads++;
  }

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

Future<void> _open(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String label) async {
  final focus = Focus.of(tester.element(find.text(label)));
  for (var i = 0; i < 32 && !focus.hasPrimaryFocus; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
  }
  expect(focus.hasPrimaryFocus, isTrue, reason: label);
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pumpAndSettle();
}

void main() {
  for (final size in [const Size(400, 360), const Size(1024, 800)]) {
    testWidgets('Desktop settings navigation at $size', (tester) async {
      final client = _Client()..settings['proxyPort'] = 3128;
      addTearDown(client.dispose);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(VelumApp(client: client, initialize: false));
      final settings = find.byKey(const ValueKey('nav-5'));
      await _open(tester, settings);
      expect(find.textContaining('127.0.0.1:3128'), findsOneWidget);
      expect(find.textContaining('Velum не блокирует'), findsOneWidget);
      expect(find.textContaining('«Процесс»'), findsOneWidget);
      for (final label in [
        'Kill Switch',
        'Сетевой фильтр Linux',
        'Все приложения используют общий маршрут',
        'Noises',
        'Mux',
        'crypt1',
        'Telegram',
      ]) {
        expect(find.textContaining(label), findsNothing, reason: label);
      }

      await _enter(tester, 'Порт локального прокси');
      expect(find.text('Порт HTTP / SOCKS'), findsOneWidget);
      expect(find.text('Готово').hitTestable(), findsOneWidget);
      await _open(tester, find.text('Готово'));
      await _open(tester, find.text('Тема оформления'));
      expect(find.text('Режим темы'), findsOneWidget);
      await _open(tester, find.text('Готово'));

      final rules = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Правила общего профиля',
      );
      await _open(tester, rules);
      expect(client.settings['routeMode'], 'rules');
      await _enter(tester, 'Профили маршрутизации');
      expect(find.byType(ArenaRouting), findsOneWidget);
      expect(find.text('Добавить правило'), findsOneWidget);
      await _open(tester, settings);
      await _open(tester, find.text('Прямые исключения'));
      expect(find.byTooltip('Действия с профилем'), findsOneWidget);
      await _open(tester, settings);
      await _open(tester, find.text('Автообновление подписок'));
      expect(find.text('Обновить все'), findsOneWidget);
      await _open(tester, settings);
      await _open(tester, find.text('Журнал и настройки клиента'));
      expect(find.byType(ArenaLogs), findsOneWidget);
      expect(client.logReads, 1);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'A subscription session explains why editing requires disconnect',
    (tester) async {
      final client = _Client()..state = 'running';
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaSettings(
              client: client,
              onRouting: () {},
              onLogs: () {},
              onSubscriptions: () {},
              advancedSettings: const SizedBox(),
            ),
          ),
        ),
      );
      expect(find.textContaining('Действуют правила подписки'), findsOneWidget);
      expect(find.textContaining('«Добавить правило»'), findsNothing);
      expect(
        find.textContaining('Для изменения исключений отключитесь'),
        findsOneWidget,
      );
    },
  );
}
