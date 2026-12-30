import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/guard_dialog.dart';
import 'package:velum/main.dart';

void main() {
  if (!Platform.isLinux) return;
  late VelumClient client;
  late Map<String, dynamic> status;
  late Map<String, dynamic> journal;
  final requests = <String>[];
  Completer<Map<String, dynamic>>? pending;
  final badge = find.textContaining('Kill Switch');
  final managed = {'managed': true, 'generation': 'a' * 64};

  setUp(() {
    status = {
      'linuxKillSwitchVersion': 1,
      'serviceMode': 'systemd',
      'tunAllowed': true,
      'state': 'disconnected',
    };
    journal = {...managed, 'state': 'pinned'};
    pending = null;
    requests.clear();
  });

  Future<void> start(WidgetTester tester) async {
    client = VelumClient(
      daemonRequest: (path, body) async {
        requests.add(path);
        if (path == 'status') {
          if (status['state'] == 'offline') throw const SocketException('down');
          return {...status};
        }
        if (path == 'guard') {
          if (pending != null) return pending!.future;
          return {...journal};
        }
        if (path == 'disconnect') {
          status['state'] = 'disconnected';
          journal = {...managed, 'state': 'stale'};
          return {...status};
        }
        throw StateError(path);
      },
    );
    addTearDown(client.dispose);
    await client.refresh();
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
  }

  Future<void> poll(WidgetTester tester, String state) async {
    status['state'] = state;
    await client.refresh();
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'small connection screen opens guard management and refreshes on close',
    (tester) async {
      tester.view.physicalSize = const Size(400, 360);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await start(tester);
      expect(find.textContaining('по журналу').hitTestable(), findsOneWidget);
      expect(find.textContaining('без VPN'), findsOneWidget);
      await tap(tester, badge);
      expect(find.byType(GuardDialog), findsOneWidget);
      expect(find.text('Отключить Kill Switch'), findsOneWidget);
      journal = {'state': 'absent'};
      await tap(tester, find.text('Закрыть'));
      expect(badge, findsNothing);
      expect(requests, ['status', 'guard', 'guard', 'guard']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('one journal read per session, re-entry and manual disconnect', (
    tester,
  ) async {
    status.addAll({'state': 'running', 'mode': 'tun', 'connectedAt': 'first'});
    journal = {...managed, 'state': 'selected'};
    await start(tester);
    expect(find.textContaining('выбран туннель VPN'), findsOneWidget);
    for (var i = 0; i < 6; i++) {
      status['uptimeSeconds'] = i;
      await poll(tester, 'running');
    }
    expect(requests.where((path) => path != 'status'), ['guard']);
    await tap(tester, find.byKey(const ValueKey('nav-1')));
    await tap(tester, find.byKey(const ValueKey('nav-0')));
    expect(requests.where((path) => path != 'status'), ['guard', 'guard']);
    await tap(tester, find.byKey(const ValueKey('arena-power')));
    expect(requests, contains('disconnect'));
    expect(find.textContaining('туннель не подтверждён'), findsOneWidget);
    expect(find.textContaining('выбран туннель VPN'), findsNothing);
    expect(requests, isNot(contains('guard/verify')));
  });

  testWidgets(
    'unavailable daemon keeps only the last observation until a fresh read',
    (tester) async {
      await start(tester);
      await poll(tester, 'offline');
      expect(find.textContaining('состояние неизвестно'), findsOneWidget);
      expect(find.textContaining('блокировка сети без VPN'), findsNothing);
      await tap(tester, find.byKey(const ValueKey('nav-1')));
      await tap(tester, find.byKey(const ValueKey('nav-0')));
      expect(find.textContaining('состояние неизвестно'), findsOneWidget);
      expect(requests, ['status', 'guard', 'status']);
      await poll(tester, 'error');
      expect(find.textContaining('туннель не подтверждён'), findsOneWidget);
      journal = {'state': 'absent'};
      await poll(tester, 'disconnected');
      expect(badge, findsNothing);
      await poll(tester, 'offline');
      expect(badge, findsNothing);
    },
  );

  testWidgets(
    'a late response cannot restore an old lock or override a newer session',
    (tester) async {
      final first = pending = Completer<Map<String, dynamic>>();
      await start(tester);
      expect(badge, findsNothing);
      pending = null;
      journal = {'state': 'absent'};
      await poll(tester, 'running');
      first.complete({...managed, 'state': 'pinned'});
      await tester.pumpAndSettle();
      expect(badge, findsNothing);
      final second = pending = Completer<Map<String, dynamic>>();
      await poll(tester, 'error');
      pending = null;
      journal = {...managed, 'state': 'pinned'};
      await poll(tester, 'disconnected');
      second.complete({'state': 'absent'});
      await tester.pumpAndSettle();
      expect(find.textContaining('без VPN'), findsOneWidget);
    },
  );

  testWidgets('manual journal opens a read-only filter instead of unlock', (
    tester,
  ) async {
    journal = {'state': 'pinned'};
    await start(tester);
    await tap(tester, find.textContaining('ручная блокировка'));
    expect(find.textContaining('настроен вручную'), findsOneWidget);
    expect(find.text('Отключить Kill Switch'), findsNothing);
    expect(requests, ['status', 'guard', 'guard']);
  });

  testWidgets(
    'no indication for an unsupported daemon or an unconfirmed first read',
    (tester) async {
      status.remove('linuxKillSwitchVersion');
      await start(tester);
      expect(requests, ['status']);
      expect(badge, findsNothing);
      status['linuxKillSwitchVersion'] = 1;
      journal = {'state': 'unconfirmed'};
      await poll(tester, 'disconnected');
      expect(requests, ['status', 'status', 'guard']);
      expect(badge, findsNothing);
    },
  );
}
