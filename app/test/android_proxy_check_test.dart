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
  const first = 'trojan://synthetic@192.0.2.1:443?sni=one.example#Alpha';
  const second = 'trojan://other@192.0.2.1:443?sni=two.example#Beta';
  const stopped = {'state': 'disconnected', 'mode': 'tun'};
  late Directory dir;
  late VelumClient client;
  late Map<String, dynamic> state;
  late FutureOr<String> Function() measure;
  late FutureOr<String> Function() read;
  final attempts = <Map<Object?, Object?>>[];
  final cancelled = <Map<Object?, Object?>>[];
  final owner = Object();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('velum-check-');
    attempts.clear();
    cancelled.clear();
    state = stopped;
    read = () => jsonEncode(state);
    measure = () => '{"latencyMs":17}';
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'directory':
          return dir.path;
        case 'status':
          return read();
        case 'proxyCheck':
          attempts.add(call.arguments as Map<Object?, Object?>);
          return measure();
        case 'cancelProxyCheck':
          cancelled.add(call.arguments as Map<Object?, Object?>);
          return '{"cancelled":true}';
        case 'disconnect':
          state = stopped;
          return jsonEncode(state);
        default:
          fail('Unexpected service command');
      }
    });
    client = await createAndroidClient();
    await client.initialize();
    await client.importText('$first\n$second');
    await client.select(0);
  });
  tearDown(() async {
    await client.shutdown();
    client.dispose();
    messenger.setMockMethodCallHandler(channel, null);
    await dir.delete(recursive: true);
  });

  Future<void> start() async {
    state = {
      'state': 'running',
      'mode': 'tun',
      'activeProfile': client.profiles.first.fingerprint,
      'activeSource': 'local',
      'verified': false,
    };
    await client.refresh();
  }

  test('only the transport is prepared, no routes, VPN, or write', () async {
    await client.saveExclusions('198.51.100.0/24');
    final catalog = File('${dir.path}/profiles.json');
    final bytes = await catalog.readAsBytes();
    expect(await client.checkAndroidProxy(owner: owner), isNull);
    final other = client.profiles.last;
    expect(await client.checkAndroidProxy(owner: owner, candidate: other), 17);
    expect(attempts.single.keys, unorderedEquals(['id', 'request']));
    final data = jsonDecode(attempts.single['request']! as String);
    expect(data['uri'], second);
    expect(data['profileSource'], 'local');
    expect(data['settings']['routeMode'], 'global');
    expect(data['settings']['rules'], isEmpty);
    expect(data['exclusions'], isEmpty);
    expect(client.selected, 0);
    expect(client.verified, isFalse);
    expect(client.state, 'disconnected');
    expect(await catalog.readAsBytes(), bytes);
  });

  test('active verification sends only the two identity markers', () async {
    await start();
    expect(
      await client.checkAndroidProxy(
        owner: owner,
        candidate: client.profiles.last,
      ),
      isNull,
    );
    expect(attempts, isEmpty);
    measure = () {
      state = {...state, 'verified': true, 'latencyMs': 60};
      return '{"latencyMs":60}';
    };
    expect(await client.checkAndroidProxy(owner: owner), 60);
    expect(attempts.single, {
      'id': isPositive,
      'activeProfile': client.profiles.first.fingerprint,
      'activeSource': 'local',
    });
    expect(client.verified, isTrue);
    expect(client.latencyMs, 60);
    state = {...state, 'verified': false}..remove('latencyMs');
    await client.refresh();
    expect(client.verified, isFalse);
  });

  test('latency alone cannot mark the VPN verified', () async {
    await start();
    expect(await client.checkAndroidProxy(owner: owner), 17);
    expect(client.verified, isFalse);
    expect(client.latencyMs, isNull);
    expect(client.running, isTrue);
  });

  test(
    'inactive and malformed results do not disconnect or leak errors',
    () async {
      await start();
      for (final data in [
        '{"latencyMs":0}',
        '{"latencyMs":8001}',
        '{"latencyMs":"1"}',
        '{"latencyMs":1,"verified":true}',
        'private transport response',
      ]) {
        measure = () => data;
        expect(await client.checkAndroidProxy(owner: owner), isNull);
        expect(client.verified, isFalse);
        expect(client.running, isTrue);
        expect(client.message, isEmpty);
      }
      measure = () => throw PlatformException(code: 'unsupported');
      await expectLater(
        client.checkAndroidProxy(owner: owner),
        throwsUnsupportedError,
      );
    },
  );

  test(
    'a cancelled request cannot cancel a later one or post a late result',
    () async {
      final response = Completer<String>();
      final started = Completer<void>();
      final secondOwner = Object();
      final p = client.profiles.first;
      measure = () {
        started.complete();
        return response.future;
      };
      final old = client.checkAndroidProxy(owner: owner, candidate: p);
      await started.future;
      client.cancelAndroidProxyCheck(secondOwner);
      expect(
        await client.checkAndroidProxy(owner: secondOwner, candidate: p),
        isNull,
      );
      expect(cancelled, isEmpty);
      client.cancelAndroidProxyCheck(owner);
      expect(await old, isNull);
      expect(cancelled.single, {'id': attempts.single['id']});
      measure = () => '{"latencyMs":21}';
      final next = client.checkAndroidProxy(owner: secondOwner, candidate: p);
      client.cancelAndroidProxyCheck(owner);
      response.complete('{"latencyMs":8}');
      expect(await next, 21);
      expect(cancelled, hasLength(1));
      expect(attempts.last['id'], isNot(attempts.first['id']));
    },
  );

  test(
    'disconnect cancels in-flight measurement and cannot be undone',
    () async {
      await start();
      final started = Completer<void>();
      final response = Completer<String>();
      measure = () {
        started.complete();
        return response.future;
      };
      final old = client.checkAndroidProxy(owner: owner);
      await started.future;
      await client.disconnect();
      expect(await old, isNull);
      expect(cancelled.single, {'id': attempts.single['id']});
      response.complete('{"latencyMs":1}');
      expect(client.state, 'disconnected');
      expect(client.verified, isFalse);
    },
  );

  test(
    'status revoking the connection during confirmation invalidates success',
    () async {
      await start();
      read = () => jsonEncode(stopped);
      expect(await client.checkAndroidProxy(owner: owner), isNull);
      expect(client.running, isFalse);
      expect(client.verified, isFalse);
    },
  );

  test(
    'a check belongs to one generation even if the URI did not change',
    () async {
      await start();
      final started = Completer<void>();
      final response = Completer<String>();
      measure = () {
        started.complete();
        return response.future;
      };
      final old = client.checkAndroidProxy(owner: owner);
      await started.future;
      state = stopped;
      await client.refresh();
      await start();
      response.complete('{"latencyMs":23}');
      expect(await old, isNull);
      expect(client.running, isTrue);
      expect(client.verified, isFalse);
    },
  );
}
