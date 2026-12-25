import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/live_routes.dart';

VelumClient _client(DaemonRequest request) {
  final client = VelumClient(
    directory: Directory('unused'),
    daemonRequest: request,
  )..state = 'running';
  addTearDown(client.dispose);
  return client;
}

Future<void> _show(WidgetTester tester, VelumClient client) =>
    tester.pumpWidget(MaterialApp(home: LiveRoutes(client: client)));

TextButton _refresh(WidgetTester tester) =>
    tester.widget<TextButton>(find.widgetWithText(TextButton, 'Обновить'));

void main() {
  testWidgets('counts connections independently of rule recognition', (
    tester,
  ) async {
    final client = _client(
      (_, _) async => {
        'entries': [
          {'kind': 'final', 'action': 'direct', 'count': 3},
          {'kind': 'unknown', 'action': 'direct', 'count': 2},
          {'kind': 'geosite:telegram', 'action': 'proxy', 'count': 4},
          {'kind': 'process', 'action': 'unknown', 'count': 7},
          {'kind': 'process', 'action': 'private/path', 'count': 1},
          {'kind': 'geoip:private.example', 'action': 'proxy', 'count': 2},
        ],
      },
    );
    await _show(tester, client);
    await tester.pumpAndSettle();
    expect(find.text('Всего соединений · 19'), findsOneWidget);
    expect(find.text('Напрямую · 5'), findsOneWidget);
    expect(find.text('Через прокси · 6'), findsOneWidget);
    expect(find.text('Путь не определён · 8'), findsOneWidget);
    expect(find.text('Тип правила неизвестен · Напрямую · 2'), findsOneWidget);
    expect(find.text('Процесс · Путь не определён · 8'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
  });

  testWidgets('invalid counts and service errors never leave partial totals', (
    tester,
  ) async {
    var calls = 0;
    final client = _client((_, _) async {
      calls++;
      if (calls == 3) throw const FormatException('private');
      return {
        'entries': [
          {'kind': 'final', 'action': 'proxy', 'count': 5},
          if (calls == 2) {'kind': 'port', 'action': 'direct', 'count': 0},
        ],
      };
    });
    await _show(tester, client);
    await tester.pumpAndSettle();
    expect(find.text('Всего соединений · 5'), findsOneWidget);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Проверьте подключение'), findsOneWidget);
      expect(find.textContaining('Всего соединений'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
    }
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 5'), findsOneWidget);
    expect(find.text('Путь не определён · 0'), findsOneWidget);
    expect(calls, 4);
  });

  testWidgets('double tap and routine status polls do not repeat a request', (
    tester,
  ) async {
    final pending = Completer<Map<String, dynamic>>();
    var requests = 0;
    var polls = 0;
    var state = 'running';
    var service = 'console';
    final client = _client((path, _) async {
      if (path == 'status') {
        return {
          'state': state,
          'serviceMode': service,
          'uptimeSeconds': ++polls,
          'downloadTotal': polls * 1024,
        };
      }
      if (++requests == 2) return pending.future;
      return {
        'entries': [
          {'kind': 'final', 'action': 'direct', 'count': 3},
        ],
      };
    });
    await client.refresh();
    await _show(tester, client);
    await tester.pumpAndSettle();
    await client.refresh();
    await tester.pump();
    expect(find.text('Напрямую · 3'), findsOneWidget);
    expect(requests, 1);

    final tap = _refresh(tester).onPressed!;
    tap();
    tap();
    await tester.pump();
    expect(requests, 2);
    expect(_refresh(tester).onPressed, isNull);
    expect(find.text('Напрямую · 3'), findsNothing);
    await client.refresh();
    await client.refresh();
    expect(client.downloadTotal, 4096);
    pending.complete({
      'entries': [
        {'kind': 'port', 'action': 'proxy', 'count': 8},
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 8'), findsOneWidget);

    service = 'systemd';
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 8'), findsNothing);
    expect(find.textContaining('Подключение изменилось'), findsOneWidget);
    state = 'offline';
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 8'), findsNothing);
    expect(_refresh(tester).onPressed, isNull);
    state = 'running';
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('Подключение изменилось'), findsOneWidget);
    expect(_refresh(tester).onPressed, isNotNull);
    expect(requests, 2);
  });

  for (final (field, changed) in [
    ('state', 'disconnected'),
    ('state', 'offline'),
    ('activeProfile', 'other'),
    ('mode', 'tun'),
    ('serviceMode', 'systemd'),
    ('connectedAt', '2026-01-01T10:05:00Z'),
    ('uptimeSeconds', 1),
  ]) {
    test(
      'late routes stay invalid after $field changes to $changed and back',
      () async {
        final pending = Completer<Map<String, dynamic>>();
        final original = <String, dynamic>{
          'state': 'running',
          'activeProfile': 'initial',
          'mode': 'proxy',
          'serviceMode': 'console',
          if (field != 'uptimeSeconds') 'connectedAt': '2026-01-01T10:00:00Z',
          'uptimeSeconds': 10,
        };
        var status = original;
        final client = _client(
          (path, _) async => path == 'status' ? status : pending.future,
        );
        await client.refresh();
        final routes = client.liveRoutes();
        status = {...original, field: changed};
        await client.refresh();
        status = original;
        await client.refresh();
        pending.complete({'entries': []});
        await expectLater(routes, throwsFormatException);
      },
    );
  }

  test(
    'a reconnect invalidates requests before and during the command',
    () async {
      final connecting = Completer<void>();
      final connected = Completer<Map<String, dynamic>>();
      var pending = Completer<Map<String, dynamic>>();
      final client = _client((path, _) {
        if (path == 'connect') {
          connecting.complete();
          return connected.future;
        }
        return pending.future;
      });
      client.profiles.add(const Profile('unused', 'test'));
      final before = client.liveRoutes();
      final command = client.reconnect();
      await connecting.future;
      pending.complete({'entries': []});
      await expectLater(before, throwsFormatException);

      pending = Completer<Map<String, dynamic>>();
      final during = client.liveRoutes();
      connected.complete({'state': 'running'});
      await command;
      expect(client.running, isTrue);
      pending.complete({'entries': []});
      await expectLater(during, throwsFormatException);
    },
  );

  test(
    'rechecking service credentials invalidates an identical session',
    () async {
      final pending = Completer<Map<String, dynamic>>();
      final client = _client((path, _) async {
        if (path == 'status') {
          return {
            'state': 'running',
            'serviceMode': 'windows-service',
            'tunAllowed': true,
          };
        }
        return pending.future;
      });
      await client.refresh();
      final routes = client.liveRoutes();
      await client.verifyWindowsService();
      pending.complete({'entries': []});
      await expectLater(routes, throwsFormatException);
    },
  );

  test(
    'disposed clients discard pending routes and reject new requests',
    () async {
      final pending = Completer<Map<String, dynamic>>();
      final client = _client((_, _) => pending.future);
      final routes = client.liveRoutes();
      client.dispose();
      pending.complete({'entries': []});
      await expectLater(routes, throwsFormatException);
      await expectLater(client.liveRoutes(), throwsFormatException);
    },
  );

  testWidgets('a new session discards the old request until manual refresh', (
    tester,
  ) async {
    final pending = Completer<Map<String, dynamic>>();
    var requests = 0;
    var start = '2026-01-01T10:00:00Z';
    final client = _client((path, _) async {
      if (path == 'status') return {'state': 'running', 'connectedAt': start};
      if (++requests == 1) return pending.future;
      return {
        'entries': [
          {'kind': 'port', 'action': 'proxy', 'count': 5},
        ],
      };
    });
    await client.refresh();
    await _show(tester, client);
    start = '2026-01-01T10:05:00Z';
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('Подключение изменилось'), findsOneWidget);
    expect(requests, 1);
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 5'), findsOneWidget);
    pending.complete({'entries': []});
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 5'), findsOneWidget);
    expect(requests, 2);
  });

  testWidgets('a late response cannot replace a different client snapshot', (
    tester,
  ) async {
    final pending = Completer<Map<String, dynamic>>();
    final first = _client((_, _) => pending.future);
    final second = _client(
      (_, _) async => {
        'entries': [
          {'kind': 'final', 'action': 'proxy', 'count': 2},
        ],
      },
    );
    await _show(tester, first);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await _show(tester, second);
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 2'), findsOneWidget);
    pending.complete({
      'entries': [
        {'kind': 'final', 'action': 'direct', 'count': 17},
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('Через прокси · 2'), findsOneWidget);
    expect(find.text('Напрямую · 17'), findsNothing);
  });
}
