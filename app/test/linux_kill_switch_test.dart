import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_settings.dart';
import 'package:velum/client.dart';
import 'package:velum/guard_dialog.dart';
import 'package:velum/linux_service.dart';

void main() {
  if (!Platform.isLinux) return;
  const uri = 'vless://synthetic-secret@vpn.example:443';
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

  setUp(() async {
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
          final enable = args[1] == 'enable';
          reading = enable
              ? {'state': 'pinned', 'managed': true}
              : {'state': 'absent'};
          return ProcessResult(
            1,
            0,
            jsonEncode(
              enable
                  ? {...plan, 'state': 'locked', 'managed': true}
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

  testWidgets(
    'settings show the managed lock without a tunnel or nft polling',
    (tester) async {
      reading = {'state': 'pinned', 'managed': true};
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
      expect(
        find.textContaining('блокировка сохраняется без VPN'),
        findsOneWidget,
      );
      expect(requests, ['status', 'guard']);
    },
  );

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
    expect(requests.last, 'guard/verify');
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
    reading['managed'] = true;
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

  Future<GuardResult?> enable() => client.changeGuard(
    GuardAction.enable,
    (state: GuardJournal.absent, managed: false),
    current: () => true,
    confirm: (_) async => true,
  );

  test(
    'untrusted path and mismatched rules cannot confirm activation',
    () async {
      safe = false;
      expect((await enable())?.confirmed, isFalse);
      expect(commands, isEmpty);
      safe = true;
      filter = 'mismatch';
      expect((await enable())?.confirmed, isFalse);
      expect(requests.last, 'guard/verify');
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
