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
  testWidgets('recovery requires a second check before unlocking', (
    tester,
  ) async {
    final client = _LinuxClient((_, _) async => {'state': 'unconfirmed'});
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
    await tester.pumpAndSettle();
    final instructions = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data!;
    expect(
      instructions,
      stringContainsInOrder([
        ' status',
        ' recover',
        ' status',
        'Если правила не совпадают с журналом, остановитесь',
        ' disable --confirm-unlock',
      ]),
    );
  });

  testWidgets('settings read the journal only on open and manual refresh', (
    tester,
  ) async {
    final requests = <(String, Object?)>[];
    final client = _LinuxClient((path, body) async {
      requests.add((path, body));
      if (path == 'guard/verify') {
        return {'state': 'selected', 'filter': 'match'};
      }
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
    final row = find.text('Kill Switch');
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
    expect(
      find.textContaining('Блокировка трафика не проверялась'),
      findsOneWidget,
    );
    expect(find.textContaining('После перезагрузки Linux'), findsOneWidget);
    expect(find.textContaining('nftables'), findsOneWidget);
    expect(requests, [('guard', null), ('guard', null)]);
    final verify = find.text('Сверить фильтр');
    await tester.ensureVisible(verify);
    await tester.pumpAndSettle();
    await tester.tap(verify);
    await tester.pumpAndSettle();
    expect(find.textContaining('совпала с журналом'), findsOneWidget);
    expect(requests, [
      ('guard', null),
      ('guard', null),
      ('guard/verify', null),
    ]);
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
    expect(find.textContaining('allow-tun'), findsNothing);
    expect(calls, 2);
    session++;
    await client.refresh();
    await tester.pumpAndSettle();
    expect(find.textContaining('allow-tun'), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.textContaining('Прежний туннель'), findsOneWidget);
    expect(find.textContaining('allow-tun'), findsNothing);
  });

  testWidgets('large text and rapid refresh after reconnect', (tester) async {
    tester.view.physicalSize = const Size(360, 320);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var reads = 0;
    final client = _LinuxClient((path, _) async {
      if (path == 'guard') {
        reads++;
        return {'state': 'stale'};
      }
      return {'state': 'stale', 'filter': 'mismatch'};
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: GuardDialog(client: client),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final refresh = find.text('Обновить');
    await tester.tap(refresh);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(find.textContaining('прежнему туннелю'), findsOneWidget);
    final verify = find.text('Сверить фильтр');
    await tester.ensureVisible(verify);
    await tester.pumpAndSettle();
    await tester.tap(verify);
    await tester.pumpAndSettle();
    final guidance = find.textContaining('локальной консоли');
    await Scrollable.ensureVisible(tester.element(guidance), alignment: 0.5);
    await tester.pumpAndSettle();
    expect(guidance.hitTestable(), findsOneWidget);
    expect(find.textContaining('Приостановите'), findsOneWidget);
    expect(tester.takeException(), isNull);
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

  testWidgets('a refresh invalidates pending and visible filter results', (
    tester,
  ) async {
    final pending = Completer<Map<String, dynamic>>();
    var checks = 0;
    final client = _LinuxClient((path, body) async {
      if (path == 'guard') return {'state': 'pinned'};
      if (++checks == 1) return pending.future;
      return {'state': 'pinned', 'filter': 'mismatch'};
    });
    addTearDown(client.dispose);
    await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
    await tester.pumpAndSettle();
    final verify = find.text('Сверить фильтр');
    final refresh = find.text('Обновить');
    await tester.tap(verify);
    await tester.pumpAndSettle();
    await tester.tap(verify);
    expect(checks, 1);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    await tester.tap(verify);
    await tester.pumpAndSettle();
    pending.complete({'state': 'pinned', 'filter': 'match'});
    await tester.pumpAndSettle();
    expect(find.textContaining('отличалась'), findsOneWidget);
    expect(find.textContaining('совпала'), findsNothing);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.textContaining('отличалась'), findsNothing);
    expect(checks, 2);
  });

  testWidgets(
    'a stale managed tunnel does not suggest reconnecting after a failed check',
    (tester) async {
      var filter = 'mismatch';
      final client = _LinuxClient(
        (path, _) async => switch (path) {
          'status' => {
            'state': 'disconnected',
            'linuxKillSwitchVersion': 1,
            'serviceMode': 'systemd',
          },
          'guard' => {
            'state': 'stale',
            'managed': true,
            'generation': 'a' * 64,
          },
          'guard/verify' => {'state': 'stale', 'filter': filter},
          _ => throw StateError(path),
        },
      );
      addTearDown(client.dispose);
      await client.refresh();
      await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
      await tester.pumpAndSettle();
      final verify = find.text('Сверить фильтр');
      for (final result in ['mismatch', 'unavailable', 'unconfirmed']) {
        filter = result;
        await tester.ensureVisible(verify);
        await tester.pumpAndSettle();
        await tester.tap(verify);
        await tester.pumpAndSettle();
        if (result == 'mismatch') {
          expect(
            find.textContaining('Приостановите настройку'),
            findsOneWidget,
          );
        }
        expect(find.textContaining('Подключите закреплённый'), findsNothing);
        expect(find.textContaining('туннель не подтверждён'), findsOneWidget);
      }
      filter = 'match';
      await tester.tap(verify);
      await tester.pumpAndSettle();
      expect(find.textContaining('совпала с журналом'), findsOneWidget);
      expect(find.textContaining('туннель не подтверждён'), findsOneWidget);
      expect(find.textContaining('Подключите закреплённый'), findsOneWidget);
    },
  );

  for (final state in ['pinned', 'stale']) {
    testWidgets(
      'busy and mismatched $state filters allow a retry without allow-tun',
      (tester) async {
        var session = 1;
        var checks = 0;
        final client = _LinuxClient((path, body) async {
          if (path == 'status') {
            return {
              'state': 'running',
              'mode': 'tun',
              'connectedAt': 'session-$session',
            };
          }
          if (path == 'guard') return {'state': state};
          return switch (++checks) {
            1 => {'state': 'unconfirmed', 'filter': 'unavailable'},
            2 => {'state': state, 'filter': 'mismatch'},
            _ => {'state': state, 'filter': 'match'},
          };
        });
        addTearDown(client.dispose);
        await client.refresh();
        await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
        await tester.pumpAndSettle();
        expect(find.textContaining('allow-tun'), findsNothing);
        for (final message in ['Попробуйте позже', 'отличалась']) {
          await tester.tap(find.text('Сверить фильтр'));
          await tester.pumpAndSettle();
          expect(find.textContaining(message), findsOneWidget);
          expect(find.textContaining('журнала изменилось'), findsNothing);
          expect(find.textContaining('allow-tun'), findsNothing);
          expect(find.textContaining('status'), findsOneWidget);
        }
        await tester.tap(find.text('Сверить фильтр'));
        await tester.pumpAndSettle();
        expect(find.textContaining('совпала'), findsOneWidget);
        expect(find.textContaining('allow-tun'), findsOneWidget);
        expect(find.textContaining('локальной консоли'), findsOneWidget);
        expect(find.textContaining('не подтверждает защиту'), findsOneWidget);
        session++;
        await client.refresh();
        await tester.pumpAndSettle();
        expect(find.textContaining('совпала'), findsNothing);
        expect(find.textContaining('Подключение изменилось'), findsOneWidget);
        expect(checks, 3);
      },
    );
  }

  testWidgets('discard verification on session change and close', (
    tester,
  ) async {
    var session = 1;
    final checks = <Completer<Map<String, dynamic>>>[];
    final client = _LinuxClient((path, body) async {
      if (path == 'status') {
        return {
          'state': 'running',
          'mode': 'tun',
          'connectedAt': 'session-$session',
        };
      }
      if (path == 'guard') return {'state': 'stale'};
      checks.add(Completer());
      return checks.last.future;
    });
    addTearDown(client.dispose);
    await client.refresh();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => GuardDialog(client: client),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    Future<void> tap(String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    await tap('Open');
    await tap('Сверить фильтр');
    session++;
    await client.refresh();
    checks.single.complete({'state': 'stale', 'filter': 'match'});
    await tester.pumpAndSettle();
    expect(find.textContaining('Подключение изменилось'), findsOneWidget);
    expect(find.textContaining('совпала'), findsNothing);
    await tap('Обновить');
    await tap('Сверить фильтр');
    await tester.tap(find.text('Закрыть'));
    checks[1].complete({'state': 'stale', 'filter': 'match'});
    await tester.pumpAndSettle();
    expect(find.textContaining('совпала'), findsNothing);
    await tap('Open');
    expect(find.textContaining('совпала'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'older daemon, malformed reply and changed journal never confirm a match',
    (tester) async {
      var count = 0;
      final client = _LinuxClient((path, body) async {
        if (path == 'guard') return {'state': 'selected'};
        return switch (++count) {
          1 => {'state': 'selected', 'filter': 'match'},
          2 => throw const FormatException('private'),
          3 => {'state': 'selected', 'filter': 'match', 'extra': 'private'},
          4 => {'state': 'selected', 'filter': 'private'},
          5 => {'state': 'selected', 'filter': 'unconfirmed'},
          6 => {'state': 'selected', 'filter': 'unavailable'},
          _ => {'state': 'stale', 'filter': 'match'},
        };
      });
      addTearDown(client.dispose);
      await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
      await tester.pumpAndSettle();
      for (final message in [
        'совпала',
        'недоступна',
        'Не удалось',
        'Не удалось',
        'Не удалось',
        'недоступна',
        'журнала изменилось',
      ]) {
        await tester.tap(find.text('Сверить фильтр'));
        await tester.pumpAndSettle();
        expect(find.textContaining(message), findsOneWidget);
        expect(find.textContaining('private'), findsNothing);
        if (count > 1) expect(find.textContaining('совпала'), findsNothing);
      }
      expect(find.textContaining('Туннель совпадает'), findsNothing);
      expect(find.text('Сверить фильтр'), findsNothing);
    },
  );

  test(
    'verify only known journal entries and reject malformed matches',
    () async {
      var calls = 0;
      var reply = <String, dynamic>{};
      final client = _LinuxClient((_, _) async {
        calls++;
        return reply;
      });
      addTearDown(client.dispose);
      for (final state in [GuardJournal.absent, GuardJournal.unconfirmed]) {
        reply = {'state': state.name, 'filter': 'match'};
        expect(await client.verifyGuard(state), GuardFilter.unconfirmed);
      }
      expect(calls, 0);
      for (final state in [
        GuardJournal.pinned,
        GuardJournal.selected,
        GuardJournal.stale,
      ]) {
        reply = {'state': state.name, 'filter': 'match'};
        expect(await client.verifyGuard(state), GuardFilter.match);
      }
      for (final state in [null, 1, 'unknown', 'SELECTED']) {
        reply = {'state': state, 'filter': 'match'};
        expect(
          await client.verifyGuard(GuardJournal.selected),
          GuardFilter.unconfirmed,
        );
      }
    },
  );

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
    expect(
      await client.verifyGuard(GuardJournal.selected),
      GuardFilter.unconfirmed,
    );
    expect(called, isFalse);
  });
}
