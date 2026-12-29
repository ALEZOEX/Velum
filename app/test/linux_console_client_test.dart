import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/linux_console.dart';
import 'package:velum/network_mode_control.dart';

const _idle = <String, dynamic>{
  'state': 'disconnected',
  'serviceMode': 'console',
  'tunAllowed': false,
  'connectionPending': false,
};

class _Console implements LinuxConsole {
  @override
  bool active = false;
  @override
  bool stopping = false;
  @override
  bool exitFailed = false;
  final starting = Completer<void>();
  Completer<void>? release;
  int starts = 0;
  int stops = 0;
  bool stopFails = false;
  @override
  Future<void> start({required String tokenFile}) async {
    starts++;
    active = true;
    stopping = false;
    exitFailed = false;
    if (!starting.isCompleted) starting.complete();
    await release?.future;
  }

  @override
  Future<void> stop() async {
    if (exitFailed) throw const FormatException('nonzero exit');
    if (!active) fail('duplicate stop');
    stopping = true;
    stops++;
    if (stopFails) throw const FormatException('stop failed');
    active = false;
    stopping = false;
  }
}

class _Windows extends VelumClient {
  _Windows(_Console console)
    : super(linuxConsole: console, daemonRequest: (_, _) async => _idle);
  @override
  bool get usesWindowsService => true;
}

class _Service extends VelumClient {
  _Service(_Console console, List<String> calls)
    : super(linuxConsole: console, daemonRequest: (path, _) async {
        calls.add(path);
        return _idle;
      });
  final checking = Completer<bool>();
  @override
  Future<bool> hasLinuxSystemd() => checking.future;
}

void main() {
  test('no bundled console on Windows or Android', () {
    final console = _Console();
    final windows = _Windows(console);
    final android = VelumClient.android(
      directory: Directory.systemTemp,
      request: (_, _) async => _idle,
    );
    addTearDown(windows.dispose);
    addTearDown(android.dispose);
    expect(windows.canStartLinuxConsole, isFalse);
    expect(android.canStartLinuxConsole, isFalse);
    expect(windows.supportsLinuxService, isFalse);
    expect(android.supportsLinuxService, isFalse);
  });

  group('explicit Linux proxy', () {
    late _Console console;
    late VelumClient client;
    late Map<String, dynamic> response;
    late List<String> requests;
    void prepare() {
      response = _idle;
      requests = [];
      console = _Console();
      client = VelumClient(
        directory: Directory.systemTemp,
        linuxConsole: console,
        daemonRequest: (path, _) async {
          requests.add(path);
          return response;
        },
      );
      addTearDown(client.dispose);
    }

    testWidgets('button starts a local process only and stops it explicitly', (
      tester,
    ) async {
      // The serialized command queue and its futures must be constructed
      // inside the widget binding's fake clock.
      prepare();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(children: [NetworkModeControl(client: client)]),
          ),
        ),
      );
      expect(console.starts, 0);
      final start = find.text('Запустить без службы');
      await tester.tap(start);
      await tester.pumpAndSettle();
      expect(find.text('Локальный режим'), findsOneWidget);
      expect(client.running, isFalse);
      expect(client.tunAllowed, isFalse);
      expect(client.state, 'disconnected');
      expect(console.starts, 1);
      expect(requests, ['status']);
      await tester.tap(find.text('Остановить локальный режим'));
      await tester.pumpAndSettle();
      expect(start, findsOneWidget);
      expect(console.stops, 1);
      expect(client.state, 'offline');
      expect(requests, ['status', 'status']);
    });

    test(
      'coalesces starts and blocks service changes while launching',
      () async {
        prepare();
        console.release = Completer<void>();
        final first = client.changeLinuxConsole(start: true);
        await console.starting.future;
        final second = client.changeLinuxConsole(start: true);
        await client.refresh();
        expect(requests, isEmpty);
        await expectLater(client.startLinuxService(), throwsFormatException);
        await expectLater(client.installLinuxService(), throwsFormatException);
        console.release!.complete();
        await Future.wait([first, second]);
        expect(console.starts, 1);
        expect(requests, ['status']);
        expect(client.canStopLinuxConsole, isTrue);
        await client.changeLinuxConsole(start: false);
      },
    );

    test('service check blocks a competing local start and reconnect', () async {
      prepare();
      final service = _Service(console, requests)
        ..profiles.add(const Profile('socks5://127.0.0.1:1234', 'Demo', id: 'one'));
      addTearDown(service.dispose);
      final result = expectLater(
        service.startLinuxService(),
        throwsFormatException,
      );
      await service.changeLinuxConsole(start: true);
      await service.reconnect();
      expect(requests, isEmpty);
      service.checking.complete(false);
      await result;
      expect(console.starts, 0);
      expect(service.canStartLinuxConsole, isTrue);
    });

    test('no fallback while protected, managed, configured for TUN or at another API', () async {
      prepare();
      client.settings['mode'] = 'tun';
      await client.changeLinuxConsole(start: true);
      client.settings['mode'] = 'proxy';
      for (final status in [
        {'serviceMode': 'systemd'},
        {'serviceMode': 'windows-service'},
        {'connectionPending': true},
      ]) {
        client.status = status;
        await client.changeLinuxConsole(start: true);
      }
      client.status = {};
      client.systemProxyStatus = SystemProxyStatus.enabled;
      await client.changeLinuxConsole(start: true);
      final other = VelumClient(
        linuxConsole: console,
        apiBase: Uri.parse('http://127.0.0.1:1111/v1/'),
        daemonRequest: (_, _) async => _idle,
      );
      addTearDown(other.dispose);
      await other.changeLinuxConsole(start: true);
      expect(console.starts, 0);
      expect(requests, isEmpty);
    });

    test('unconfirmed startup releases only the owned child', () async {
      prepare();
      for (final bad in [
        {'serviceMode': 'systemd'},
        {'state': 'running'},
        {'tunAllowed': true},
        {'connectionPending': true},
        {'connectionPending': null},
      ]) {
        response = {..._idle, ...bad};
        await client.changeLinuxConsole(start: true);
        expect(client.message, contains('не подтверждён'));
        expect(client.ownsLinuxConsole, isFalse);
        expect(client.state, 'offline');
      }
      expect(console.stops, 5);
      expect(requests, everyElement('status'));
    });

    test('a server starting a connection during stop stays online', () async {
      prepare();
      await client.changeLinuxConsole(start: true);
      response = {..._idle, 'connectionPending': true};
      await client.changeLinuxConsole(start: false);
      expect(client.canStopLinuxConsole, isFalse);
      expect(console.stops, 0);
      expect(client.message, contains('Сначала отключите'));
      await client.prepareForExit();
      await client.finishExit();
      expect(console.stops, 1);
      expect(requests, ['status', 'status']);
    });

    test(
      'cancel exit keeps idle child and final exit closes it once',
      () async {
        prepare();
        await client.changeLinuxConsole(start: true);
        await client.prepareForExit();
        expect(console.active, isTrue);
        await client.cancelExit();
        expect(console.active, isTrue);
        await client.prepareForExit();
        await client.finishExit();
        await client.finishExit();
        expect(console.stops, 1);
        expect(requests, ['status', 'status']);
      },
    );

    test('a failed stop is retryable without posting disconnect', () async {
      prepare();
      await client.changeLinuxConsole(start: true);
      response = {..._idle, 'state': 'running', 'mode': 'proxy'};
      await client.refresh();
      await client.prepareForExit();
      console.stopFails = true;
      await expectLater(client.finishExit(), throwsFormatException);
      expect(console.active, isTrue);
      console.stopFails = false;
      await client.finishExit();
      expect(console.active, isFalse);
      expect(requests, ['status', 'status']);
    });

    test('offline stop retry waits only for the owned child', () async {
      prepare();
      await client.changeLinuxConsole(start: true);
      console.stopFails = true;
      await client.changeLinuxConsole(start: false);
      response = {..._idle, 'state': 'offline'};
      await client.refresh();
      expect(client.canStopLinuxConsole, isTrue);
      console.stopFails = false;
      requests.clear();
      await client.changeLinuxConsole(start: false);
      expect(requests, isEmpty);
      expect(console.stops, 2);
      expect(console.active, isFalse);
    });

    test('retry after late exit leaves the new port owner alone', () async {
      prepare();
      await client.changeLinuxConsole(start: true);
      response = {..._idle, 'state': 'running', 'mode': 'proxy'};
      await client.refresh();
      await client.prepareForExit();
      console.stopFails = true;
      await expectLater(client.finishExit(), throwsFormatException);
      console.active = false;
      requests.clear();
      await client.prepareForExit(retry: true);
      await client.finishExit();
      expect(requests, isEmpty);
      expect(console.stops, 1);
    });

    test('late nonzero exit requires an explicit forced exit', () async {
      prepare();
      await client.changeLinuxConsole(start: true);
      await client.prepareForExit();
      console.active = false;
      console.exitFailed = true;
      await expectLater(client.finishExit(), throwsFormatException);
      await client.prepareForExit(retry: true);
      await expectLater(client.finishExit(), throwsFormatException);
      await client.finishExit(force: true);
      await client.finishExit();
      expect(requests, ['status']);
    });

    test('direct shutdown stops only the owned child on retry', () async {
      prepare();
      await client.changeLinuxConsole(start: true);
      response = {..._idle, 'state': 'running', 'mode': 'proxy'};
      await client.refresh();
      requests.clear();
      console.stopFails = true;
      await expectLater(
        client.shutdown(disconnectConsole: true),
        throwsFormatException,
      );
      console.stopFails = false;
      await client.shutdown(disconnectConsole: true);
      expect(console.stops, 2);
      expect(requests, isEmpty);
    });

    test('shutdown during spawn joins the child before exit', () async {
      prepare();
      console.release = Completer<void>();
      final task = client.changeLinuxConsole(start: true);
      await console.starting.future;
      final shutdown = client.prepareForExit();
      console.release!.complete();
      await Future.wait([task, shutdown]);
      expect(console.active, isFalse);
      expect(requests, isEmpty);
      await client.finishExit();
      expect(console.stops, 1);
    });
  }, skip: !Platform.isLinux);
}
