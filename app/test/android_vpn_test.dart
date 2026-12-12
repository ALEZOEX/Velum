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
  final calls = <String>[];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-android-');
    calls.clear();
    status = stopped;
    connect = (_) => jsonEncode(running);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'directory') {
        expect(call.arguments, isNull);
        return directory.path;
      }
      final body = jsonDecode(call.arguments as String) as Map<String, dynamic>;
      if (call.method != 'connect') expect(body, isEmpty);
      return switch (call.method) {
        'status' => jsonEncode(status),
        'connect' => connect(body),
        'disconnect' => jsonEncode(stopped),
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

  test('denial and external revocation allow immediate retry', () async {
    await client.initialize();
    await client.importText(profiles);
    connect = (_) =>
        throw PlatformException(code: 'permission_denied', message: 'unused');
    await client.toggle();
    expect(client.running, isFalse);
    expect(client.message, contains('Android не разрешил'));
    connect = (_) => jsonEncode(running);
    await client.toggle();
    expect(client.running, isTrue);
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
  });
}
