import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_vpn.dart';
import 'package:velum/client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/vpn');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const profiles =
      'trojan://fake@192.0.2.1:443#Alpha\ntrojan://fake@192.0.2.2:443#Beta';
  const stopped = {'state': 'disconnected'};
  const running = {
    'state': 'running',
    'mode': 'tun',
    'activeProfile': '328c5c5b02a7bae4',
    'verified': false,
  };

  late Directory directory;
  late VelumClient client;
  late Map<String, dynamic> status;
  late FutureOr<String> Function(Map<String, dynamic>) connect;
  late FutureOr<String> Function() disconnect;
  late FutureOr<String> Function() readStatus;
  late FutureOr<String> Function() ping;
  final calls = <String>[];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-android-');
    calls.clear();
    status = stopped;
    readStatus = () => jsonEncode(status);
    ping = () => fail('Unexpected endpoint probe');
    connect = (_) => jsonEncode(running);
    disconnect = () => jsonEncode(stopped);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'directory') {
        expect(call.arguments, isNull);
        return directory.path;
      }
      if (call.method == 'endpointPing') {
        expect(call.arguments, isNull);
        return ping();
      }
      final body = jsonDecode(call.arguments as String) as Map<String, dynamic>;
      if (call.method != 'connect') expect(body, isEmpty);
      return switch (call.method) {
        'status' => readStatus(),
        'connect' => connect(body),
        'disconnect' => disconnect(),
        'logs' => '{"entries":[{"level":"INFO","message":"example"}]}',
        _ => throw MissingPluginException(),
      };
    });
    client = await createAndroidClient();
  });

  tearDown(() async {
    await client.shutdown();
    client.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test(
    'manual endpoint ping carries no URI and never reports internet health',
    () async {
      await client.initialize();
      await client.importText(profiles);
      expect(await client.pingActiveAndroidEndpoint(), isNull);
      expect(calls, isNot(contains('endpointPing')));
      status = {...running, 'activeProfile': client.profiles.first.fingerprint};
      await client.refresh();
      ping = () => '{"latencyMs":31}';
      expect(await client.pingActiveAndroidEndpoint(), 31);
      expect(calls.last, 'endpointPing');
      expect(client.running, isTrue);
      expect(client.verified, isFalse);
      for (final body in [
        '{"latencyMs":0}',
        '{"latencyMs":2501}',
        '{"latencyMs":"28"}',
        '{"latencyMs":5,"state":"disconnected"}',
        'malformed',
      ]) {
        ping = () => body;
        expect(await client.pingActiveAndroidEndpoint(), isNull);
        expect(client.running, isTrue);
      }
      ping = () => throw PlatformException(code: 'unsupported');
      await expectLater(
        client.pingActiveAndroidEndpoint(),
        throwsUnsupportedError,
      );
      expect(client.message, isEmpty);
    },
  );

  test(
    'a late native ping after reconnect is discarded even for the same URI',
    () async {
      await client.initialize();
      await client.importText(profiles);
      final active = {
        ...running,
        'activeProfile': client.profiles.first.fingerprint,
      };
      status = active;
      await client.refresh();
      final pending = Completer<String>();
      final sent = Completer<void>();
      ping = () {
        sent.complete();
        return pending.future;
      };
      final old = client.pingActiveAndroidEndpoint();
      await sent.future;
      status = stopped;
      await client.refresh();
      status = active;
      await client.refresh();
      pending.complete('{"latencyMs":7}');
      expect(await old, isNull);
      expect(client.running, isTrue);
      expect(client.verified, isFalse);
    },
  );

  test('private storage, TUN-only settings and JSON commands', () async {
    await client.initialize();
    expect(calls, ['directory', 'status']);
    expect(client.proxyManager, isNull);
    expect(client.message, isEmpty);
    await client.importText(profiles);
    await client.saveExclusions('example.org, 192.0.2.0/24');
    await client.saveSettings({
      'mode': 'proxy',
      'systemProxy': true,
      'mtu': 1350,
      'ipv6': false,
    });
    expect(client.settings['systemProxy'], false);
    await client.activateProfile(1);
    Map<String, dynamic>? sent;
    connect = (body) {
      sent = body;
      return jsonEncode(running);
    };
    await client.toggle();
    expect(client.running, isTrue);
    expect(client.verified, isFalse);
    expect(sent!['uri'], profiles.split('\n').last);
    expect(sent!['profileSource'], 'local');
    expect(sent!['settings']['mode'], 'tun');
    expect(sent!['settings']['mtu'], 1350);
    expect(sent!['settings']['ipv6'], false);
    expect(sent!['exclusions'], ['example.org', '192.0.2.0/24']);
    expect(File('${directory.path}/profiles.json').existsSync(), isTrue);
    expect(File('${directory.path}/token').existsSync(), isFalse);
    await client.refreshLogs();
    expect(client.logs.single['message'], 'example');
    await client.toggle();
    expect(client.state, 'disconnected');
    expect(calls, ['directory', 'status', 'connect', 'logs', 'disconnect']);
  });

  for (final enabled in [false, true]) {
    test('cold start with no TUN and autoConnect=$enabled', () async {
      await client.initialize();
      await client.importText(profiles);
      await client.activateProfile(1);
      expect(client.selected, 1);
      await client.saveSettings({'autoConnect': enabled});
      await client.shutdown();
      client.dispose();
      client = await createAndroidClient();
      calls.clear();
      final requests = <String>[];
      connect = (body) {
        requests.add(body['uri'] as String);
        return jsonEncode(running);
      };
      await client.initialize();
      expect(requests, enabled ? [profiles.split('\n').last] : isEmpty);
      expect(client.running, enabled);
      expect(client.selected, 1);
    });
  }

  test('system restore takes precedence over startup auto-connect', () async {
    await client.importText(profiles);
    await client.saveSettings({'autoConnect': true});
    status = {'state': 'connecting'};
    await client.initialize();
    expect(client.settings['autoConnect'], isTrue);
    expect(client.connecting, isTrue);
    expect(calls, isNot(contains('connect')));
    status = {'state': 'error', 'error': 'Проверьте параметры профиля.'};
    await client.refresh();
    expect(client.profileSelectionLocked, isFalse);
    await client.activateProfile(1);
    expect(client.selected, 1);
    await client.toggle();
    expect(client.running, isTrue);
    expect(calls.where((method) => method == 'connect'), hasLength(1));
  });

  test('denial and external revocation allow immediate retry', () async {
    await client.initialize();
    await client.importText(profiles);
    connect = (_) =>
        throw PlatformException(code: 'permission_denied', message: 'unused');
    await client.toggle();
    expect(client.running, isFalse);
    expect(client.message, contains('Android не разрешил'));
    await client.refresh();
    expect(
      client.message,
      contains('Android не разрешил'),
      reason: 'a background poll must not hide a permission error',
    );
    connect = (body) {
      expect(body['uri'], profiles.split('\n').first);
      return jsonEncode({
        ...running,
        'activeProfile': client.profiles.first.fingerprint,
        'activeSource': 'local',
      });
    };
    await client.toggle();
    expect(client.running, isTrue);
    expect(client.activeProfileMismatch, isFalse);
    expect(client.message, isEmpty);
    await client.refresh();
    expect(client.running, isFalse);
    await client.toggle();
    expect(client.running, isTrue);
    expect(calls.where((method) => method == 'connect'), hasLength(3));
    expect(calls, isNot(contains('disconnect')));
  });

  test(
    'restores active server by its URI hash and keeps it on failed handover',
    () async {
      await client.importText(profiles);
      status = running;
      await client.initialize();
      expect(client.selected, 1);
      expect(client.activeProfileMismatch, isFalse);
      connect = (_) => throw PlatformException(
        code: 'vpn_error',
        message: 'Смена не выполнена',
      );
      await client.activateProfile(0);
      expect(client.selected, 1);
      expect(client.message, 'Смена не выполнена');
      await client.refresh();
      expect(client.message, 'Смена не выполнена');
      status = {...running, 'state': 'reconnecting', 'error': 'Нет сети'};
      await client.refresh();
      expect(client.message, 'Нет сети');
      status = running;
      await client.refresh();
      expect(client.message, isEmpty);
      connect = (_) => jsonEncode(running);
      await client.activateProfile(0);
      expect(client.selected, 1, reason: 'service still reports Beta');
      connect = (_) =>
          jsonEncode({...running, 'activeProfile': '64ab6e703b5860c9'});
      await client.activateProfile(0);
      expect(client.selected, 0);
      expect(
        jsonDecode(
          File('${directory.path}/profiles.json').readAsStringSync(),
        )['selected'],
        0,
      );
    },
  );

  test(
    'background retry restores and protects the saved profile until stopped',
    () async {
      await client.importText(profiles);
      status = {
        ...running,
        'state': 'reconnecting',
        'error': 'Нет доступной сети.',
      };
      await client.initialize();
      expect(client.running, isFalse);
      expect(client.message, 'Нет доступной сети.');
      expect(client.selected, 1);
      await client.activateProfile(0);
      expect(client.selected, 1);
      expect(
        jsonDecode(
          File('${directory.path}/profiles.json').readAsStringSync(),
        )['selected'],
        1,
      );
      await client.toggle();
      expect(calls, ['directory', 'status', 'disconnect']);
      expect(client.state, 'disconnected');
      expect(client.selected, 1);
    },
  );

  test(
    'always-on refusal keeps the background retry visible and stoppable',
    () async {
      status = {...running, 'state': 'reconnecting'};
      await client.initialize();
      const message = 'Сначала отключите постоянный VPN в настройках Android.';
      disconnect = () =>
          throw PlatformException(code: 'vpn_error', message: message);
      await client.toggle();
      expect(client.state, 'reconnecting');
      expect(client.message, message);
      expect(client.busy, isFalse);
      disconnect = () => jsonEncode(stopped);
      await client.toggle();
      expect(client.state, 'disconnected');
      expect(calls, [
        'directory',
        'status',
        'disconnect',
        'status',
        'disconnect',
      ]);
    },
  );

  test(
    'failed switch rechecks status even if an old status poll is in flight',
    () async {
      await client.importText(profiles);
      status = running;
      await client.initialize();
      final oldStatus = Completer<String>();
      readStatus = () {
        readStatus = () => jsonEncode(stopped);
        return oldStatus.future;
      };
      final poll = client.refresh();
      connect = (_) => throw PlatformException(
        code: 'vpn_error',
        message: 'Смена не выполнена',
      );
      await client.activateProfile(0);
      oldStatus.complete(jsonEncode(running));
      await poll;
      expect(client.running, isFalse);
      expect(client.state, 'disconnected');
      expect(client.message, 'Смена не выполнена');
      expect(client.selected, 1);
    },
  );

  test(
    'failed handover that stopped the old tunnel clears stale running state',
    () async {
      await client.importText(profiles);
      status = running;
      await client.initialize();
      status = stopped;
      connect = (_) => throw PlatformException(
        code: 'vpn_error',
        message: 'Смена не выполнена',
      );
      await client.activateProfile(0);
      expect(client.selected, 1);
      expect(client.state, 'disconnected');
      expect(client.message, 'Смена не выполнена');
    },
  );

  test('invalid native response never discloses its content', () async {
    await client.initialize();
    await client.importText(profiles);
    connect = (_) => 'secret malformed response';
    await client.toggle();
    expect(client.message, 'Некорректный ответ службы VPN.');
    expect(client.running, isFalse);
    connect = (_) => '{"state":"running","uptimeSeconds":"bad"}';
    await client.toggle();
    expect(client.message, 'Некорректный ответ службы VPN.');
    expect(client.running, isFalse);
    connect = (_) => jsonEncode({...running, 'activeSource': 'invalid-source'});
    await client.toggle();
    expect(client.message, 'Некорректный ответ службы VPN.');
    expect(client.running, isFalse);
    for (final fields in [
      {'requestCommitted': true},
      {'state': 'reconnecting', 'requestCommitted': 'true'},
      {'state': 'reconnecting', 'requestCommitted': true, 'scopeInvalid': true},
      {'state': 'reconnecting', 'requestCommitted': true, 'activeProfile': ''},
    ]) {
      connect = (_) => jsonEncode({...running, ...fields});
      await client.toggle();
      expect(client.message, 'Некорректный ответ службы VPN.');
      expect(client.running, isFalse);
    }
  });

  test('a background poll cannot acknowledge a replacement command', () async {
    status = {...running, 'state': 'reconnecting', 'requestCommitted': true};
    await client.initialize();
    expect(client.state, 'offline');
  });

  test('unknown service state never triggers a new connection', () async {
    await client.importText(profiles);
    status = {'state': 'unexpected'};
    await client.initialize();
    expect(client.state, 'offline');
    status = running;
    await client.toggle();
    expect(client.running, isTrue);
    expect(client.selected, 1);
    expect(calls, ['directory', 'status', 'status']);
  });
}
