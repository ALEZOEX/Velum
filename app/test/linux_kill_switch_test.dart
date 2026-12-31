import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_settings.dart';
import 'package:velum/client.dart';
import 'package:velum/guard_dialog.dart';
import 'package:velum/linux_service.dart';

void main() {
  if (!Platform.isLinux) return;
  const uri = 'vless://synthetic-secret@vpn.example:443';
  final generation = 'a' * 64;
  final replacement = 'b' * 64;
  final managed = {
    'state': 'pinned',
    'managed': true,
    'generation': generation,
  };
  final digest = sha256.convert(utf8.encode(uri)).toString();
  final plan = {
    'profile': digest,
    'interface': 'eth0',
    'endpoint': '192.0.2.5',
    'protocol': 'tcp',
    'port': 443,
  };
  late VelumClient client;
  late Map<String, dynamic> status, reading, reply;
  late List<List<String>> commands;
  late List<String> requests;
  late bool safe;
  late String filter;
  late String? receiptGeneration;
  Completer<void>? polkit;
  Completer<void>? refresh;
  bool replaceDuringVerify = false;
  bool cleanupFails = false;
  int? helperExit;
  bool changedBeforeFailure = false;

  setUp(() async {
    helperExit = null;
    changedBeforeFailure = false;
    polkit = null;
    refresh = null;
    replaceDuringVerify = false;
    cleanupFails = false;
    receiptGeneration = generation;
    commands = [];
    requests = [];
    safe = true;
    filter = 'match';
    status = {
      'linuxKillSwitchVersion': 1,
      'state': 'disconnected',
      'tunAllowed': true,
      'serviceMode': 'systemd',
    };
    reading = {'state': 'absent'};
    reply = {...plan};
    client = VelumClient(
      daemonRequest: (path, body) async {
        requests.add(path);
        if (path == 'guard/plan') {
          expect(body, {
            'uri': uri,
            'settings': {'mode': 'tun', 'interface': 'eth0'},
          });
          return reply;
        }
        if (path == 'disconnect') {
          expect(body, isEmpty);
          status['state'] = cleanupFails ? 'error' : 'disconnected';
          return {...status};
        }
        if (path == 'guard' && refresh != null) await refresh!.future;
        if (path == 'guard/verify' && replaceDuringVerify) {
          reading['generation'] = replacement;
        }
        expect(body, isNull);
        return switch (path) {
          'status' => {...status},
          'guard' => {...reading},
          'guard/verify' => {'state': reading['state'], 'filter': filter},
          _ => throw StateError(path),
        };
      },
      linuxServiceController: LinuxServiceController(
        runner: (exe, args) async {
          if (exe == '/usr/bin/stat') {
            final mode = args.last.endsWith('pkexec')
                ? '89ed'
                : args.last.endsWith('.py')
                ? (safe ? '81ed' : 'a1ff')
                : '41ed';
            return ProcessResult(1, 0, '0 $mode 1', '');
          }
          commands.add([exe, ...args]);
          if (polkit != null) await polkit!.future;
          if (helperExit case final code?) {
            if (changedBeforeFailure) reading = {...managed};
            return ProcessResult(
              1,
              code,
              'synthetic-secret',
              'synthetic-secret',
            );
          }
          final enable = args[1] == 'enable';
          reading = enable ? {...managed} : {'state': 'absent'};
          return ProcessResult(
            1,
            0,
            jsonEncode(
              enable
                  ? {
                      ...plan,
                      'state': 'locked',
                      'managed': true,
                      'generation': ?receiptGeneration,
                    }
                  : {'state': 'disabled'},
            ),
            '',
          );
        },
      ),
    );
    addTearDown(client.dispose);
    client.profiles.add(const Profile(uri, 'Server'));
    client.settings.addAll({'mode': 'tun', 'interface': 'eth0'});
    await client.refresh();
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(home: GuardDialog(client: client)));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> openSettings(WidgetTester tester) async {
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
    await tester.pumpAndSettle();
  }

  Future<GuardResult?> enable() => client.changeGuard(
    GuardAction.enable,
    (state: GuardJournal.absent, managed: false, generation: null),
    current: () => true,
    confirm: (_) async => true,
  );

  testWidgets(
    'Polkit keeps the dialog open and the old settings badge stays hidden on refresh',
    (tester) async {
      reading = {...managed};
      await openSettings(tester);
      await tap(tester, 'Kill Switch');
      await tap(tester, 'Отключить Kill Switch');
      polkit = Completer<void>();
      await tap(tester, 'Разрешить прямой доступ');
      expect(commands.single.last, generation);
      expect(commands.single.join(' '), isNot(contains('synthetic-secret')));
      await tester.tapAt(const Offset(2, 2));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(GuardDialog), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Закрыть'))
            .onPressed,
        isNull,
      );
      polkit!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Kill Switch отключён.'), findsOneWidget);
      refresh = Completer<void>();
      await tap(tester, 'Закрыть');
      expect(
        find.textContaining('блокировка сохраняется без VPN'),
        findsNothing,
      );
      refresh!.complete();
      await tester.pumpAndSettle();
      expect(
        find.textContaining('блокировка сохраняется без VPN'),
        findsNothing,
      );
    },
  );

  testWidgets('new generation during unlock prompt invalidates consent', (
    tester,
  ) async {
    reading = {...managed};
    await open(tester);
    await tap(tester, 'Отключить Kill Switch');
    reading['generation'] = replacement;
    await tap(tester, 'Разрешить прямой доступ');
    expect(commands, isEmpty);
    expect(find.textContaining('Обновите данные'), findsOneWidget);
    expect(find.textContaining(replacement), findsNothing);
  });

  testWidgets('failed cleanup cannot unlock before a successful disconnect', (
    tester,
  ) async {
    reading = {...managed};
    // Create the connection queue within the widget's fake async zone.
    client = VelumClient(daemonRequest: client.daemonRequest);
    addTearDown(client.dispose);
    status['state'] = 'error';
    await client.refresh();
    cleanupFails = true;
    await open(tester);
    await tap(tester, 'Завершить отключение');
    expect(requests, containsAllInOrder(['disconnect', 'status', 'guard']));
    expect(find.text('Отключить Kill Switch'), findsNothing);
    cleanupFails = false;
    await tap(tester, 'Завершить отключение');
    expect(find.text('Отключить Kill Switch'), findsOneWidget);
    expect(commands, isEmpty);
  });

  test('missing or malformed generations never authorize unlock', () async {
    for (final value in [null, 1, 'a' * 63, 'A' * 64, 'x' * 64]) {
      reading = {'state': 'pinned', 'managed': true, 'generation': ?value};
      final before = await client.readGuard();
      expect(before, unknownGuard);
      await expectLater(
        client.changeGuard(
          GuardAction.disable,
          before,
          current: () => true,
          confirm: (_) async => fail('Unexpected confirmation'),
        ),
        throwsFormatException,
      );
    }
    expect(commands, isEmpty);
  });

  test(
    'replacement during verify and stale receipts never confirm activation',
    () async {
      replaceDuringVerify = true;
      final result = await enable();
      expect(result?.confirmed, isFalse);
      expect(result?.filter, GuardFilter.journalChanged);
      replaceDuringVerify = false;
      for (final value in [null, 'A' * 64, replacement]) {
        reading = {'state': 'absent'};
        receiptGeneration = value;
        expect((await enable())?.confirmed, isFalse);
      }
    },
  );

  testWidgets(
    'settings show the managed lock without a tunnel or nft polling',
    (tester) async {
      reading = {...managed};
      await openSettings(tester);
      expect(
        find.textContaining('блокировка сохраняется без VPN'),
        findsOneWidget,
      );
      expect(requests, ['status', 'guard']);
    },
  );

  testWidgets('dismissing Polkit while unlocking keeps the filter visible', (
    tester,
  ) async {
    reading = {...managed};
    helperExit = 126;
    await open(tester);
    await tap(tester, 'Отключить Kill Switch');
    await tap(tester, 'Разрешить прямой доступ');
    expect(
      find.textContaining('Подтверждение в Polkit отменено'),
      findsOneWidget,
    );
    expect(find.text('Отключить Kill Switch'), findsOneWidget);
    expect(find.text('Kill Switch отключён.'), findsNothing);
    expect(find.textContaining('synthetic-secret'), findsNothing);
    expect(requests, contains('guard/verify'));
    expect(commands, hasLength(1));
  });

  testWidgets(
    'missing authorization points to the session agent without retry',
    (tester) async {
      helperExit = 127;
      await open(tester);
      await tap(tester, 'Включить Kill Switch');
      await tap(tester, 'Заблокировать сеть');
      expect(find.textContaining('агент авторизации Polkit'), findsOneWidget);
      expect(find.text('Включить Kill Switch'), findsOneWidget);
      expect(find.textContaining('synthetic-secret'), findsNothing);
      expect(requests.last, 'guard');
      expect(commands, hasLength(1));
    },
  );

  testWidgets('a mismatched filter takes priority over an authorization hint', (
    tester,
  ) async {
    reading = {...managed};
    filter = 'mismatch';
    helperExit = 127;
    await open(tester);
    await tap(tester, 'Отключить Kill Switch');
    await tap(tester, 'Разрешить прямой доступ');
    expect(find.textContaining('Изменение не подтверждено'), findsOneWidget);
    expect(find.textContaining('агент авторизации Polkit'), findsNothing);
    expect(find.text('Kill Switch отключён.'), findsNothing);
    expect(requests, contains('guard/verify'));
    expect(commands, hasLength(1));
  });

  testWidgets('a failed helper cannot override a newer verified policy', (
    tester,
  ) async {
    helperExit = 126;
    changedBeforeFailure = true;
    await open(tester);
    await tap(tester, 'Включить Kill Switch');
    await tap(tester, 'Заблокировать сеть');
    expect(find.textContaining('Изменение не подтверждено'), findsOneWidget);
    expect(
      find.textContaining('Подтверждение в Polkit отменено'),
      findsNothing,
    );
    expect(find.text('Отключить Kill Switch'), findsOneWidget);
    expect(requests, contains('guard/verify'));
    expect(find.textContaining('synthetic-secret'), findsNothing);
    expect(commands, hasLength(1));
  });

  testWidgets('plan, cancel, lock, verify and explicitly unlock', (
    tester,
  ) async {
    await open(tester);
    await tap(tester, 'Включить Kill Switch');
    final warning = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data!;
    for (final detail in [
      '192.0.2.5',
      '443',
      'eth0',
      'TCP',
      'SSH',
      'DHCP',
      'DNS',
      'перезагрузки',
      'recover',
      '--confirm-unlock',
    ]) {
      expect(warning, contains(detail));
    }
    expect(warning, isNot(contains('synthetic-secret')));
    await tap(tester, 'Отмена');
    expect(commands, isEmpty);
    await tap(tester, 'Включить Kill Switch');
    await tap(tester, 'Заблокировать сеть');
    expect(commands.single, [
      '/usr/bin/pkexec',
      LinuxServiceController.guardScript,
      'enable',
      '--confirm-network-lock',
      '--profile',
      digest,
      '--interface',
      'eth0',
      '--endpoint',
      '192.0.2.5',
      '--protocol',
      'tcp',
      '--port',
      '443',
    ]);
    expect(requests.reversed.take(2), ['guard', 'guard/verify']);
    expect(find.textContaining('совпала с журналом'), findsOneWidget);
    expect(find.textContaining('allow-tun'), findsNothing);
    await tap(tester, 'Отключить Kill Switch');
    expect(commands, hasLength(1));
    await tap(tester, 'Разрешить прямой доступ');
    expect(commands.last, [
      '/usr/bin/pkexec',
      LinuxServiceController.guardScript,
      'disable',
      '--confirm-unlock',
      '--generation',
      generation,
    ]);
    expect(requests.last, 'guard');
    expect(find.text('Kill Switch отключён.'), findsOneWidget);
  });

  testWidgets('reject changed profile during confirmation', (tester) async {
    await open(tester);
    await tap(tester, 'Включить Kill Switch');
    client.profiles[0] = const Profile('other', 'Server');
    await tap(tester, 'Заблокировать сеть');
    expect(commands, isEmpty);
    expect(find.textContaining('выбранный профиль'), findsOneWidget);
  });

  testWidgets('manual journal, connected VPN and old daemon are read-only', (
    tester,
  ) async {
    reading = {'state': 'pinned'};
    await open(tester);
    expect(find.text('Отключить Kill Switch'), findsNothing);
    reading = {...managed};
    client.state = 'running';
    await tap(tester, 'Обновить');
    expect(find.text('Отключить Kill Switch'), findsNothing);
    client.status.remove('linuxKillSwitchVersion');
    client.state = 'disconnected';
    reading = {'state': 'absent'};
    await tap(tester, 'Обновить');
    expect(find.text('Включить Kill Switch'), findsNothing);
    expect(commands, isEmpty);
  });

  testWidgets('pending operation can only reconcile after confirmation', (
    tester,
  ) async {
    reading = {'state': 'unconfirmed'};
    await open(tester);
    await tap(tester, 'Восстановить журнал');
    expect(commands, isEmpty);
    await tap(tester, 'Сверить и восстановить');
    expect(commands.single, [
      '/usr/bin/pkexec',
      LinuxServiceController.guardScript,
      'recover',
    ]);
  });

  test(
    'untrusted path and mismatched rules cannot confirm activation',
    () async {
      safe = false;
      expect((await enable())?.confirmed, isFalse);
      expect(commands, isEmpty);
      safe = true;
      filter = 'mismatch';
      expect((await enable())?.confirmed, isFalse);
      expect(requests.reversed.take(2), ['guard', 'guard/verify']);
    },
  );

  test('reject malformed or stale plan before authorization', () async {
    for (final patch in [
      {'profile': '0' * 64},
      {'endpoint': 'vpn.example'},
      {'endpoint': '127.0.0.1'},
      {'interface': 'lo'},
      {'interface': 'eth1'},
      {'port': 53},
      {'port': 443.0},
      {'protocol': 'TCP'},
      {'error': 'synthetic-secret'},
    ]) {
      reply = {...plan, ...patch};
      await expectLater(enable(), throwsFormatException);
    }
    expect(commands, isEmpty);
  });
}
