import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_source_apps.dart';
import 'package:velum/android_vpn.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

const block = {'type': 'domain', 'value': 'blocked.invalid', 'action': 'block'};
const tcp = {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'};
const udp = {'type': 'protocol', 'value': 'udp', 'action': 'proxy'};
const approved = RouteProfile('Xray', 'rules', [
  {'type': 'domain', 'value': 'direct.invalid', 'action': 'direct'},
  block,
  tcp,
  udp,
]);
final id = '10320:${base64Encode(List.filled(32, 7))}';
final packages = {'org.example.game': id};
const a = Subscription(
  id: 'A',
  url: 'https://example.invalid/a',
  title: 'One',
  approvedRouting: approved,
  suggestedRouting: approved,
);
const b = Subscription(
  id: 'B',
  url: 'https://example.invalid/b',
  title: 'Two',
  approvedRouting: approved,
);
const one = Profile(
  'trojan://synthetic@node.invalid:443',
  'Node',
  id: 'a',
  subscriptionId: 'A',
);
const two = Profile(
  'trojan://synthetic@node.invalid:443',
  'Node',
  id: 'b',
  subscriptionId: 'B',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late VelumClient client;
  late List<Map<String, dynamic>> calls;
  late List<Map<String, dynamic>> validations;
  Completer<bool>? barrier;
  Future<Map<String, dynamic>> request(
    String method,
    Map<String, dynamic>? body,
  ) async {
    if (method == 'validateAppScope') {
      validations.add(body!);
      return {'valid': await barrier?.future ?? true};
    }
    if (method == 'forgetSource') return {'forgotten': true};
    if (method == 'connect') calls.add(body!);
    if (method == 'geodata') return {'entries': []};
    return {'state': 'disconnected', 'mode': 'tun'};
  }

  VelumClient open() {
    final c = VelumClient.android(directory: temp, request: request)
      ..state = 'disconnected';
    addTearDown(c.dispose);
    return c;
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('velum-android-scope-');
    addTearDown(() => temp.delete(recursive: true));
    barrier = null;
    calls = [];
    validations = [];
    client = open()
      ..subscriptions.addAll([a, b])
      ..profiles.addAll([one, two])
      ..exclusions = 'should-not-be-sent.invalid';
  });

  test('only persists for one approved source, preserves blocks and keeps all selected traffic on the proxy', () async {
    final ids = {...packages};
    await client.setAndroidSourceApps(a, 'only', ids);
    ids.clear();
    expect(validations.single, {'mode': 'only', 'identities': packages});
    final source = client.subscriptions.first;
    expect(source.androidApps.identities, packages);
    expect(() => source.androidApps.identities.clear(), throwsUnsupportedError);
    expect(source.approvedRouting, same(approved));
    await client.reconnect();
    expect(calls.single['androidAppScope'], validations.single);
    expect(calls.single['exclusions'], isEmpty);
    expect(calls.single['settings']['rules'], [block, tcp, udp]);
    client.selected = 1;
    await client.reconnect();
    expect(calls.last.containsKey('androidAppScope'), isFalse);
    expect(calls.last['settings']['rules'], approved.rules);
    expect(calls.last['profileSource'], isNot(calls.first['profileSource']));
    final backup = client.exportBackup();
    expect(backup, isNot(contains('androidAppScope')));
    expect(backup, isNot(contains(id)));
    expect(backup, isNot(contains(packages.keys.single)));
    final restored = open();
    await restored.initialize();
    expect(restored.subscriptions.first.androidApps.identities, packages);
    expect(restored.subscriptions.last.androidApps.custom, isFalse);
  });

  test('except passes the provider policy unchanged and returning to provider removes the override', () async {
    await client.setAndroidSourceApps(a, 'except', packages);
    final current = client.subscriptions.first;
    await client.reconnect();
    expect(calls.single['settings']['rules'], approved.rules);
    expect(calls.single['androidAppScope'], {
      'mode': 'except',
      'identities': packages,
    });
    expect(
      current.copyWith(title: 'Other').androidApps,
      same(current.androidApps),
    );
    expect(
      current
          .copyWith(replaceApproval: true, approvedRouting: approved)
          .androidApps
          .custom,
      isFalse,
    );
    await client.setAndroidSourceApps(current, 'all', const {});
    await client.reconnect();
    expect(calls.last.containsKey('androidAppScope'), isFalse);
    expect(validations.last, {'mode': 'all', 'identities': {}});
    expect(client.subscriptions.first.androidApps.custom, isFalse);
    expect(
      await File('${temp.path}/profiles.json').readAsString(),
      isNot(contains(id)),
    );
  });

  test(
    'portable documents and links cannot authorize Android exceptions',
    () async {
      final backup = jsonDecode(client.exportBackup());
      backup['subscriptions'][0]['androidAppScope'] = {
        'mode': 'except',
        'identities': packages,
      };
      await client.restoreBackup(jsonEncode(backup));
      expect(client.subscriptions.first.androidApps.custom, isFalse);
      expect(client.subscriptions.first.approvedRouting, isNull);
      await expectLater(
        client.setAndroidSourceApps(
          client.subscriptions.first,
          'except',
          packages,
        ),
        throwsFormatException,
      );
      expect(validations, isEmpty);
    },
  );

  test(
    'foreign, empty and stale identities fail before a split can be saved',
    () async {
      for (final value in <Object?>[
        null,
        {'mode': 'only', 'identities': {}},
        {
          'mode': 'except',
          'identities': {'/bin/x': id},
        },
        {
          'mode': 'only',
          'identities': {'game': '10010:bad'},
        },
        {'mode': 'all', 'identities': packages},
        {'mode': 'except', 'identities': packages, 'url': 'bad'},
        {
          'mode': 'except',
          'identities': {for (var i = 0; i < 129; i++) 'test.game$i': id},
        },
      ]) {
        expect(() => AndroidSourceApps.fromJson(value), throwsFormatException);
      }
      barrier = Completer<bool>()..complete(false);
      await expectLater(
        client.setAndroidSourceApps(a, 'only', packages),
        throwsFormatException,
      );
      expect(client.subscriptions.first, same(a));
      expect(client.busy, isFalse);
      expect(await File('${temp.path}/profiles.json').exists(), isFalse);
    },
  );

  test('a different subscription generation cannot inherit delayed package approval', () async {
    barrier = Completer<bool>();
    final pending = client.setAndroidSourceApps(a, 'except', packages);
    await pumpEventQueue();
    expect(validations, hasLength(1));
    expect(client.busy, isTrue);
    final replacement = a.copyWith(title: 'Updated');
    client.subscriptions[0] = replacement;
    barrier!.complete(true);
    await expectLater(pending, throwsFormatException);
    expect(client.subscriptions.first, same(replacement));
    expect(client.subscriptions.first.androidApps.custom, isFalse);
    expect(client.busy, isFalse);
  });

  test('native scope validation uses only the local apps channel and never writes global preferences', () async {
    const vpn = MethodChannel('app.velum/vpn');
    const apps = MethodChannel('app.velum/apps');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final recorded = <MethodCall>[];
    messenger.setMockMethodCallHandler(vpn, (call) async {
      if (call.method == 'forgetSource') {
        final data = jsonDecode(call.arguments as String) as Map;
        expect(data.keys, ['source']);
        expect(data['source'], matches(RegExp(r'^[0-9a-f]{16}$')));
        return '{"forgotten":true}';
      }
      expect(call.method, 'directory');
      return temp.path;
    });
    messenger.setMockMethodCallHandler(apps, (call) async {
      recorded.add(call);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(vpn, null);
      messenger.setMockMethodCallHandler(apps, null);
    });
    final native = await createAndroidClient();
    addTearDown(native.dispose);
    native.state = 'disconnected';
    native.subscriptions.add(a);
    await native.setAndroidSourceApps(a, 'only', packages);
    expect(recorded.single.method, 'validate');
    expect(recorded.single.arguments, {'mode': 'only', 'identities': packages});
  });
}
