import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/linux_service.dart';
import 'package:velum/network_mode_control.dart';

class _LinuxClient extends VelumClient {
  _LinuxClient(this.serviceState, LinuxServiceController controller)
    : super(
        linuxServiceController: controller,
        daemonRequest: (path, body) async => {
          'state': 'disconnected',
          'tunAllowed': true,
        },
      );

  final LinuxServiceState serviceState;

  @override
  Future<LinuxServiceState> checkLinuxServiceState() async => serviceState;

  @override
  Future<bool> hasLinuxSystemd() async => true;
}

void main() {
  late List<List<String>> calls;
  late Set<String> files;
  String? unsafePath;
  String unsafeStat = '1000 81ed 1';
  late LinuxServiceController controller;
  late ProcessResult polkitResult;

  setUp(() {
    calls = [];
    polkitResult = ProcessResult(1, 0, '', '');
    unsafePath = null;
    unsafeStat = '1000 81ed 1';
    files = {
      '/usr/local/lib/velum/velum-service-control',
      '/usr/local/lib/velum/linux_service_installer.py',
    };
    controller = LinuxServiceController(
      executable: '/opt/velum/app/build/linux/x64/release/bundle/velum',
      exists: (name) async => files.contains(name),
      runner: (executable, arguments) async {
        calls.add([executable, ...arguments]);
        if (executable == '/usr/bin/stat') {
          final name = arguments.last;
          final regular =
              name.endsWith('.sh') ||
              name.endsWith('.py') ||
              name.endsWith('.policy') ||
              [
                'velumd',
                'sing-box',
                'xray',
                'velum-service-control',
              ].contains(name.split('/').last);
          return ProcessResult(
            1,
            0,
            name == unsafePath
                ? unsafeStat
                : '0 ${regular ? '81ed' : '41ed'} ${regular ? '1' : '2'}',
            '',
          );
        }
        expect(executable, '/usr/bin/pkexec');
        return polkitResult;
      },
    );
  });

  test('probe is passive and install rechecks the helper', () async {
    expect(await controller.installationMode(), LinuxInstallMode.polkit);
    expect(calls.every((call) => call.first == '/usr/bin/stat'), isTrue);
    unsafePath = '/usr/local/lib/velum/linux_service_installer.py';
    unsafeStat = '0 a1ff 1';
    await expectLater(
      controller.install(tokenFile: '/home/gui/token'),
      throwsFormatException,
    );
    expect(await controller.installationMode(), LinuxInstallMode.unsafe);
    expect(calls.any((call) => call.first == '/usr/bin/pkexec'), isFalse);
  });

  test(
    'user bundle permits terminal guidance only until a file is replaced',
    () async {
      const installer = '/home/me/bundle/scripts/install-linux-service.sh';
      files.clear();
      files.add(installer);
      var replaced = false;
      final bundle = LinuxServiceController(
        executable: '/home/me/bundle/velum',
        exists: (name) async => files.contains(name),
        runner: (program, args) async {
          if (program == '/usr/bin/id') return ProcessResult(1, 0, '1000', '');
          expect(program, '/usr/bin/stat');
          final name = args.last;
          if (args.first == '--format=%u') {
            return ProcessResult(1, 0, '1000', '');
          }
          final mode = name == installer && replaced
              ? 'a1ff'
              : files.contains(name) ||
                    name.contains('/scripts/') ||
                    name.contains('/bin/') ||
                    name.contains('/packaging/linux/') ||
                    name.endsWith('/velum')
              ? '81ed'
              : '41ed';
          return ProcessResult(
            1,
            0,
            '${name == '/home' ? 0 : 1000} $mode 1',
            '',
          );
        },
      );
      expect(await bundle.installationMode(), LinuxInstallMode.terminal);
      await expectLater(
        bundle.install(tokenFile: '/home/me/token'),
        throwsFormatException,
      );
      replaced = true;
      expect(await bundle.installationMode(), LinuxInstallMode.unsafe);
    },
  );

  test(
    'installed GUI reinstall passes exact custom token and no USER or bin-dir',
    () async {
      await controller.install(tokenFile: '/home/gui/custom/token');
      expect(calls.last, [
        '/usr/bin/pkexec',
        '/usr/local/lib/velum/velum-service-control',
        'install',
        '--token-file',
        '/home/gui/custom/token',
      ]);
      expect(calls.any((call) => call.contains('which')), isFalse);
    },
  );

  test('trusted repository is found relative to executable', () async {
    files.clear();
    files.add('/opt/velum/scripts/install-linux-service.sh');
    await controller.install(tokenFile: '/home/gui/custom/token');
    expect(calls.last[1], '/opt/velum/scripts/install-linux-service.sh');
    expect(calls.any((call) => call.last == '/opt/velum/bin/sing-box'), isTrue);
  });

  test(
    'untrusted repository removal script is rejected before Polkit',
    () async {
      files.clear();
      files.add('/opt/velum/scripts/install-linux-service.sh');
      unsafePath = '/opt/velum/scripts/uninstall-linux-service.sh';
      await expectLater(
        controller.install(tokenFile: '/home/gui/token'),
        throwsFormatException,
      );
      expect(calls.any((call) => call.first == '/usr/bin/pkexec'), isFalse);
    },
  );

  test('missing trusted installer keeps bootstrap explicit', () async {
    files.clear();
    await expectLater(
      controller.install(tokenFile: '/home/gui/token'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'trusted-installer-required',
        ),
      ),
    );
    expect(calls, isEmpty);
  });

  for (final value in ['1000 41ed 2', '0 41ff 2', '0 a1ff 1']) {
    test('untrusted ancestor is rejected before Polkit: $value', () async {
      unsafePath = '/usr/local/lib/velum';
      unsafeStat = value;
      await expectLater(
        controller.install(tokenFile: '/home/gui/token'),
        throwsFormatException,
      );
      expect(calls.any((call) => call.first == '/usr/bin/pkexec'), isFalse);
    });
  }

  for (final value in ['1000 81ed 1', '0 81ff 1', '0 a1ff 1', '0 81ed 2']) {
    test('untrusted executable is rejected before Polkit: $value', () async {
      unsafePath = '/usr/local/lib/velum/velum-service-control';
      unsafeStat = value;
      await expectLater(
        controller.install(tokenFile: '/home/gui/token'),
        throwsFormatException,
      );
      expect(calls.any((call) => call.first == '/usr/bin/pkexec'), isFalse);
    });
  }

  test(
    'uninstall always uses checked helper without destructive fallback',
    () async {
      await controller.control('uninstall');
      expect(calls.last, [
        '/usr/bin/pkexec',
        '/usr/local/lib/velum/velum-service-control',
        'uninstall',
      ]);
      expect(
        calls.any(
          (call) =>
              call.last == '/usr/local/lib/velum/linux_service_installer.py',
        ),
        isTrue,
      );
    },
  );

  for (final (state, button, action) in [
    (LinuxServiceState.installedStopped, 'Запустить службу', 'start'),
    (LinuxServiceState.unavailable, 'Перезапустить службу', 'restart'),
  ]) {
    testWidgets('Linux service dialog sends only $action for $state', (
      tester,
    ) async {
      final client = _LinuxClient(state, controller);
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: NetworkModeControl(client: client)),
        ),
      );
      await tester.tap(find.text('Как включить VPN для всей системы'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(button));
      await tester.pumpAndSettle();

      expect(calls.where((call) => call.first != '/usr/bin/stat'), [
        [
          '/usr/bin/pkexec',
          '/usr/local/lib/velum/velum-service-control',
          action,
        ],
      ]);
      expect(client.tunAllowed, isTrue);
      expect(find.text('Управление службой Linux'), findsNothing);
    }, skip: !Platform.isLinux);
  }

  test(
    'an active or changing connection cannot be stopped through Polkit',
    () async {
      final client = _LinuxClient(LinuxServiceState.running, controller);
      addTearDown(client.dispose);
      for (final state in [
        'running',
        'connecting',
        'reconnecting',
        'disconnecting',
      ]) {
        client.state = state;
        for (final change in <Future<void> Function()>[
          client.stopLinuxService,
          client.uninstallLinuxService,
          () => client.startLinuxService(restart: true),
          client.installLinuxService,
        ]) {
          await expectLater(change(), throwsFormatException);
        }
        expect(calls, isEmpty);
        expect(client.state, state);
      }
    },
    skip: !Platform.isLinux,
  );

  test('control rejects unsupported actions before invoking Polkit', () async {
    await expectLater(controller.control('reload'), throwsFormatException);
    expect(calls, isEmpty);
  });

  test(
    'missing Polkit agent suggests the requested restart without retrying',
    () async {
      polkitResult = ProcessResult(1, 127, '', 'No authentication agent found');
      final client = _LinuxClient(LinuxServiceState.unavailable, controller);
      addTearDown(client.dispose);
      await expectLater(
        client.startLinuxService(restart: true),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('sudo systemctl restart velum.service'),
          ),
        ),
      );
      expect(calls.where((call) => call.first != '/usr/bin/stat'), [
        [
          '/usr/bin/pkexec',
          '/usr/local/lib/velum/velum-service-control',
          'restart',
        ],
      ]);
      expect(client.tunAllowed, isFalse);
    },
    skip: !Platform.isLinux,
  );

  for (final action in ['start', 'restart']) {
    test('helper validation failure prevents $action', () async {
      unsafePath = '/usr/local/lib/velum/linux_service_installer.py';
      await expectLater(controller.control(action), throwsFormatException);
      expect(calls.any((call) => call.first == '/usr/bin/pkexec'), isFalse);
    });
  }
}
