import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_settings.dart';
import 'package:velum/client.dart';
import 'package:velum/guard_dialog.dart';

class _LinuxClient extends VelumClient {
  _LinuxClient(DaemonRequest request) : super(daemonRequest: request);

  @override
  bool get supportsGuardJournal => true;
}

void main() {
  testWidgets('settings read the journal only on open and manual refresh', (
    tester,
  ) async {
    final requests = <(String, Object?)>[];
    final client = _LinuxClient((path, body) async {
      requests.add((path, body));
      return {'state': requests.length == 1 ? 'absent' : 'selected'};
    });
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(400, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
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
    final row = find.text('Сетевой фильтр Linux');
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(row, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('нет записи'), findsOneWidget);
    expect(find.textContaining('nftables'), findsOneWidget);
    expect(find.textContaining('status'), findsOneWidget);
    expect(requests, [('guard', null)]);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.textContaining('совпадает'), findsOneWidget);
    expect(find.textContaining('Блокировка трафика не проверялась'), findsOneWidget);
    expect(find.textContaining('nftables'), findsOneWidget);
    expect(requests, [('guard', null), ('guard', null)]);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(GuardDialog), findsNothing);
  });

  testWidgets('ignore previous sessions and invalidate visible results', (
    tester,
  ) async {
    final pending = Completer<Map<String, dynamic>>();
    var calls = 0;
    var session = 1;
    final client = _LinuxClient((path, body) async {
      if (path == 'status') {
        return {
          'state': 'running',
          'mode': 'tun',
          'connectedAt': 'session-$session',
        };
      }
      if (++calls == 1) return pending.future;
      return {'state': calls == 2 ? 'pinned' : 'stale'};
    });
    addTearDown(client.dispose);
    await client.refresh();
    await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
    final button = find.text('Обновить');
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(calls, 1);
    session++;
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('изменилось'), findsOneWidget);
    expect(calls, 1);
    await tester.tap(button);
    await tester.pumpAndSettle();
    pending.complete({'state': 'selected'});
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('пока не выбран'), findsOneWidget);
    expect(find.textContaining('allow-tun'), findsOneWidget);
    expect(calls, 2);
    session++;
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('allow-tun'), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.textContaining('Прежний туннель'), findsOneWidget);
    expect(find.textContaining('allow-tun'), findsOneWidget);
  });

  testWidgets('reject malformed replies and hide daemon details', (
    tester,
  ) async {
    var count = 0;
    final client = _LinuxClient(
      (_, _) async => switch (++count) {
        1 => {'state': 'selected', 'extra': 'private'},
        2 => {'state': 'private'},
        3 => {'state': 'unconfirmed'},
        _ => throw const FormatException('private'),
      },
    );
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
    for (var i = 1; i <= 4; i++) {
      if (i > 1) await tester.tap(find.text('Обновить'));
      await tester.pumpAndSettle();
      expect(count, i);
      expect(find.textContaining('Не удалось'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
    }
  });

  test('discard a journal response after client disposal', () async {
    final pending = Completer<Map<String, dynamic>>();
    final client = _LinuxClient((_, _) => pending.future);
    final reading = client.guardJournal();
    client.dispose();
    pending.complete({'state': 'selected'});
    expect(await reading, GuardJournal.unconfirmed);
  });

  test('Android does not request the Linux journal', () async {
    var called = false;
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) async {
        called = true;
        return {};
      },
    );
    addTearDown(client.dispose);
    expect(client.supportsGuardJournal, isFalse);
    expect(await client.guardJournal(), GuardJournal.unconfirmed);
    expect(called, isFalse);
  });
}
