import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_connection.dart';
import 'package:velum/arena_traffic.dart';
import 'package:velum/client.dart';

void main() {
  const title = 'Скорость за последнюю минуту';
  late VelumClient client;
  late Map<String, dynamic> status;
  late List<String> requests;

  setUp(() {
    requests = [];
    status = {
      'state': 'running',
      'mode': 'proxy',
      'connectedAt': '2026-02-01T10:00:00Z',
      'uptimeSeconds': 10,
      'downloadRate': 4096,
      'uploadRate': 0,
    };
  });

  // Construct the client's queued futures inside testWidgets' fake clock.
  Future<void> startClient() async {
    client = VelumClient(
      directory: Directory('unused'),
      daemonRequest: (path, _) async {
        requests.add(path);
        return Map.of(status);
      },
    );
    addTearDown(client.dispose);
    await client.refresh();
  }

  Future<void> show(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaConnection(
            client: client,
            onImport: () => fail('Unexpected import'),
            onSubscriptions: () {},
            onInspect: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> poll(WidgetTester tester, Map<String, Object?> changes) async {
    status.addAll(changes);
    await client.refresh();
    await tester.pump();
  }

  testWidgets('statistics expand independently of power and update live', (
    tester,
  ) async {
    await startClient();
    await show(tester);
    expect(find.text(title), findsNothing);
    expect(find.byTooltip('Показать график скорости'), findsOneWidget);
    expect(find.text('0 Б/с'), findsOneWidget);
    await poll(tester, {
      'uptimeSeconds': 13,
      'downloadRate': 1024,
      'uploadRate': 123,
    });
    await tester.tap(find.text('00:00:13'));
    await tester.pumpAndSettle();
    expect(find.text(title), findsOneWidget);
    expect(find.text('Приём · пик 4 КБ/с'), findsOneWidget);
    expect(find.text('Отправка · пик 123 Б/с'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('Приём, за 3 с от 4 КБ/с до 1 КБ/с')),
      findsOneWidget,
    );
    await poll(tester, {'uploadRate': 0});
    expect(find.text('Отправка · пик 0 Б/с'), findsOneWidget);
    Focus.of(tester.element(find.text('00:00:13'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text(title), findsNothing);
    expect(requests, ['status', 'status', 'status']);
    expect(client.running, isTrue);
  });

  testWidgets('partial series respect poll jitter and gaps per direction', (
    tester,
  ) async {
    await startClient();
    await show(tester);
    await tester.tap(find.text('00:00:10'));
    await tester.pump();
    expect(
      find.bySemanticsLabel(RegExp('Приём, одно наблюдение')),
      findsOneWidget,
    );
    await poll(tester, {
      'uptimeSeconds': 14,
      'downloadRate': 1023,
      'uploadRate': null,
    });
    expect(find.text('Приём · пик 4 КБ/с'), findsOneWidget);
    expect(find.text('Отправка · нет данных'), findsOneWidget);
    await poll(tester, {
      'uptimeSeconds': 15,
      'downloadRate': 1024,
      'uploadRate': 1,
    });
    expect(find.bySemanticsLabel(RegExp('Приём, за 5 с')), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('Отправка, одно наблюдение')),
      findsOneWidget,
    );
    await poll(tester, {
      'uptimeSeconds': 20,
      'downloadRate': 1023,
      'uploadRate': 0,
    });
    expect(find.text('Приём · пик 1023 Б/с'), findsOneWidget);
    expect(find.text('Отправка · пик 0 Б/с'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('Приём, одно наблюдение')),
      findsOneWidget,
    );
  });

  testWidgets('expanded chart keeps check and disconnect reachable', (
    tester,
  ) async {
    await startClient();
    await show(tester);
    await tester.tap(find.text('00:00:10'));
    await tester.pumpAndSettle();
    final check = find.text('Проверить');
    await tester.ensureVisible(check);
    await tester.pumpAndSettle();
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(requests, ['status', 'check']);
    expect(find.text(title), findsOneWidget);
    final power = find.byKey(const ValueKey('arena-power'));
    await tester.ensureVisible(power);
    await tester.pumpAndSettle();
    status['state'] = 'offline';
    await tester.tap(power);
    await tester.pumpAndSettle();
    expect(requests, ['status', 'check', 'disconnect']);
    expect(find.byType(ArenaTraffic), findsNothing);
  });

  testWidgets('only observed seconds within this session survive tab changes', (
    tester,
  ) async {
    await startClient();
    await show(tester);
    await tester.pumpWidget(const SizedBox());
    // Simulate ordinary polls on another tab, without any chart rebuilds.
    for (var i = 13; i <= 70; i += 3) {
      status['uptimeSeconds'] = i;
      status['downloadRate'] = i == 13 ? 2048 : 10;
      await client.refresh();
    }
    await show(tester);
    await tester.tap(find.text('10 Б/с'));
    await tester.pumpAndSettle();
    expect(find.text('Приём · пик 4 КБ/с'), findsOneWidget);
    await poll(tester, {'uptimeSeconds': 71});
    expect(find.text('Приём · пик 2 КБ/с'), findsOneWidget);
    await poll(tester, {'uptimeSeconds': 77});
    expect(find.text('Приём · пик 10 Б/с'), findsOneWidget);
    await poll(tester, {
      'connectedAt': '2026-02-01T10:10:00Z',
      'downloadRate': 8,
    });
    expect(find.text('Приём · пик 8 Б/с'), findsOneWidget);
    await poll(tester, {'uptimeSeconds': 1, 'downloadRate': 4});
    expect(find.text('Приём · пик 4 Б/с'), findsOneWidget);
    await poll(tester, {'state': 'offline'});
    expect(find.byType(ArenaTraffic), findsNothing);
    await poll(tester, {'state': 'running', 'downloadRate': 0});
    await tester.tap(find.text('00:00:01'));
    await tester.pumpAndSettle();
    expect(find.text('Приём · пик 0 Б/с'), findsOneWidget);
  });

  testWidgets(
    'missing and malformed readings are distinct from measured zero',
    (tester) async {
      await startClient();
      await show(tester);
      await tester.tap(find.text('4 КБ/с'));
      await tester.pumpAndSettle();
      await poll(tester, {'uptimeSeconds': 13, 'downloadRate': null});
      expect(find.text('Приём · нет данных'), findsOneWidget);
      expect(find.text('Отправка · пик 0 Б/с'), findsOneWidget);
      await poll(tester, {'downloadRate': -1, 'uploadRate': '5'});
      expect(find.text('Для графика пока нет данных'), findsOneWidget);
      expect(find.textContaining('Б/с'), findsNothing);
      await poll(tester, {'uptimeSeconds': null, 'downloadRate': 5});
      expect(find.text('Для графика пока нет данных'), findsOneWidget);
      expect(find.text('5 Б/с'), findsOneWidget);
      await poll(tester, {'uptimeSeconds': 16});
      expect(find.text('Приём · пик 5 Б/с'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a narrow chart wraps large text and keeps both directions', (
    tester,
  ) async {
    status['downloadRate'] = 1 << 60;
    await startClient();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
            child: SingleChildScrollView(
              child: SizedBox(width: 280, child: ArenaTraffic(client: client)),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('00:00:10'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Приём · пик'), findsOneWidget);
    expect(find.textContaining('Отправка · пик'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
