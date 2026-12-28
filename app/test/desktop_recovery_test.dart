import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/tray_service.dart';

import 'proxy_client_lifecycle_test.dart' show ControlledDaemon;
import 'system_proxy_test.dart' show FakeLinuxProxy, clone;
import 'tray_service_test.dart'
    show MockTrayManagerAdapter, MockWindowActionAdapter;
import 'window_close_test.dart' show TestExitInteraction;

class _TransientTrayFailure extends MockTrayManagerAdapter {
  @override
  Future<void> destroy() async {
    await super.destroy();
    if (destroyCalls == 1) throw StateError('tray temporarily unavailable');
  }
}

class _Client extends VelumClient {
  _Client(Directory directory, ControlledDaemon daemon)
    : super(directory: directory, daemonRequest: daemon.request);

  Future<void>? lastToggle;

  @override
  Future<void> toggle() => lastToggle = super.toggle();
}

void main() {
  late Directory directory;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-crash-');
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test(
    'a live HTTP listener cannot validate an interrupted KDE port change',
    () async {
      const host = '127.0.0.1';
      final os = FakeLinuxProxy(kde: true);
      final original = clone(os.fields);
      final manager = os.manager(directory);
      await manager.enable(host: host, port: 2080);
      os.failKey = 'httpsProxy';
      await expectLater(
        manager.enable(host: host, port: 2081),
        throwsFormatException,
      );
      expect(os.fields['httpProxy'], 'http://$host:2081');
      expect(os.fields['httpsProxy'], 'http://$host:2080');
      os.failKey = null;
      final journal = jsonDecode(await manager.backupFile.readAsString()) as Map;
      expect(journal['phase'], 'applying');
      // Prior versions kept 'active' even with an unfinished OS write.
      journal['phase'] = 'active';
      await manager.backupFile.writeAsString(jsonEncode(journal));
      final restarted = os.manager(directory);
      final status = await restarted.getStatus(host, 2081);
      final recovered = await restarted.recoverIfOrphaned(
        host: host,
        port: 2081,
        isVpnRunning: true,
        isProxyInboundActive: true,
        userWantsProxy: true,
      );
      expect(status, isNot(SystemProxyStatus.enabled));
      expect(recovered, isTrue);
      expect(os.fields, original);
      expect(await restarted.backupFile.exists(), isFalse);
    },
    skip: !Platform.isLinux,
  );

  test('console exit cancels a retry after a core crash', () async {
    final daemon = ControlledDaemon()..serviceMode = 'console';
    final client = VelumClient(
      directory: directory,
      daemonRequest: (path, body) async {
        final response = await daemon.request(path, body);
        return {...response, 'connectionPending': daemon.state == 'error'};
      },
    );
    try {
      await client.refresh();
      expect(client.running, isTrue);
      await client.prepareForExit();
      daemon.state = 'error';
      await client.finishExit();
      expect(daemon.disconnects, 1);
      expect(daemon.state, 'disconnected');
    } finally {
      await client.shutdown();
      client.dispose();
    }
  });

  test('console exit requires confirmation that retries stopped', () async {
    final daemon = ControlledDaemon()..serviceMode = 'console';
    final client = VelumClient(
      directory: directory,
      daemonRequest: (path, body) async {
        final response = await daemon.request(path, body);
        return {...response, 'connectionPending': daemon.disconnects == 1};
      },
    );
    try {
      await client.refresh();
      await client.prepareForExit();
      await expectLater(client.finishExit(), throwsFormatException);
      expect(daemon.state, 'disconnected');
      await client.finishExit();
      expect(daemon.disconnects, 2);
    } finally {
      await client.shutdown();
      client.dispose();
    }
  });

  group('desktop tray', () {
    late ControlledDaemon daemon;
    late _Client client;
    late MockWindowActionAdapter window;
    late VelumTrayService service;
    setUp(() {
      daemon = ControlledDaemon();
      client = _Client(directory, daemon);
      window = MockWindowActionAdapter();
    });
    tearDown(() async {
      service.dispose();
      await client.shutdown();
      client.dispose();
    });

    test('Retry repeats a failed tray destruction before closing', () async {
      final tray = _TransientTrayFailure();
      final interaction = TestExitInteraction();
      interaction.failure = (_) async => interaction.failures == 1
          ? ExitFailureAction.retry
          : ExitFailureAction.cancel;
      service = VelumTrayService(
        client: client,
        trayAdapter: tray,
        windowAdapter: window,
        exitInteraction: interaction,
      );
      await service.initialize();
      await service.exitApplication();
      expect(tray.destroyCalls, 2);
      expect(interaction.failures, 1);
      expect(window.closeCalls, 1);
    });

    for (final state in ['offline', 'connecting', 'reconnecting']) {
      test('Connect never dispatches disconnect while $state', () async {
        final tray = MockTrayManagerAdapter();
        service = VelumTrayService(
          client: client,
          trayAdapter: tray,
          windowAdapter: window,
        );
        client.profiles.add(const Profile('hy2://test@192.0.2.1:443', 'A'));
        await client.reconnect();
        expect(client.running, isTrue);
        if (state == 'offline') {
          daemon.offline = true;
        } else {
          daemon.state = state;
        }
        await client.refresh();
        expect(client.state, state);
        await service.initialize();
        final action = tray.currentMenu!.getMenuItem('toggle')!;
        // The API can recover before the next status poll.
        daemon.offline = false;
        service.onTrayMenuItemClick(action);
        await client.lastToggle;
        expect(
          action.label == 'Подключиться' && daemon.disconnects > 0,
          isFalse,
          reason: 'The current menu must describe the command it sends.',
        );
      });
    }
  });
}
