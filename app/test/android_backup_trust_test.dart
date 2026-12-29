import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_source_apps.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

const _policy = RouteProfile('Xray', 'rules', [
  {'type': 'domain', 'value': 'provider.invalid', 'action': 'direct'},
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);
const _node = Profile(
  'trojan://synthetic@node.invalid:443',
  'Node',
  id: 'node',
  subscriptionId: 'feed',
);
final _scope = AndroidSourceApps('only', {
  'org.example.private': '10203:${base64Encode(List.filled(32, 7))}',
});
final _source = Subscription(
  id: 'feed',
  title: 'Feed',
  url: 'https://feed.invalid/list',
  suggestedRouting: _policy,
  approvedRouting: _policy,
  androidApps: _scope,
);
const _empty = '{"format":"velum-backup","version":2,"profiles":[]}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File store;
  late bool failCleanup;
  final forgotten = <Map<String, dynamic>>[];
  final connections = <Map<String, dynamic>>[];

  VelumClient open() {
    final client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        if (method == 'forgetSource') {
          forgotten.add(body!);
          if (failCleanup) throw StateError('private-native-detail');
          return {'forgotten': true};
        }
        if (method == 'connect') connections.add(body!);
        return {'state': 'disconnected', 'mode': 'tun'};
      },
    )..state = 'disconnected';
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
    return client;
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('velum-backup-trust-');
    addTearDown(() => root.delete(recursive: true));
    directory = Directory('${root.path}/store');
    store = File('${directory.path}/profiles.json');
    failCleanup = false;
    forgotten.clear();
    connections.clear();
  });

  for (final prepare in [true, false]) {
    final step = prepare ? 'directory creation' : 'file replacement';
    test(
      'failed $step rolls back the live scope and releases the restore lock',
      () async {
        final client = open()
          ..subscriptions.add(_source)
          ..profiles.add(_node)
          ..exclusions = 'global.invalid';
        final settings = client.settings;
        // Use conflicting file types so the failure works even as root.
        final FileSystemEntity obstacle = prepare
            ? await File(directory.path).create()
            : await Directory(store.path).create(recursive: true);
        await expectLater(
          client.restoreBackup(_empty),
          throwsA(isA<FileSystemException>()),
        );
        expect(forgotten, [
          {'source': 'all'},
        ]);
        expect(client.profileSelectionLocked, isFalse);
        expect(client.profiles.single, same(_node));
        expect(client.subscriptions.single, same(_source));
        expect(client.settings, same(settings));
        expect(client.exclusions, 'global.invalid');
        expect(connections, isEmpty);
        if (!prepare) {
          final remaining = await directory.list(followLinks: false).single;
          expect(remaining, isA<Directory>());
          expect(
            await FileSystemEntity.identical(remaining.path, obstacle.path),
            isTrue,
          );
        }
        await obstacle.delete();
        await client.reconnect();
        expect(connections.single['androidAppScope'], _scope.toJson());
        expect(connections.single['exclusions'], isEmpty);
        expect(
          connections.single['settings']['rules'],
          _policy.rules.skip(1).toList(),
        );
        await client.restoreBackup(_empty);
        expect(client.profiles, isEmpty);
        expect(
          jsonDecode(await store.readAsString())['subscriptions'],
          isEmpty,
        );
      },
    );
  }

  test('failed recovery preserves a damaged store and keeps normal writes blocked until retry', () async {
    await directory.create();
    const damaged =
        '{"version":99,"profiles":[],"private":"private-file-detail"}';
    await store.writeAsString(damaged);
    final client = open();
    await client.initialize();
    expect(client.message, isNotEmpty);
    expect(client.message, isNot(contains('private-file-detail')));
    await expectLater(
      client.restoreBackup(
        '{"format":"velum-backup","profiles":[],"selected":3,"version":2}',
      ),
      throwsFormatException,
    );
    expect(forgotten, isEmpty);
    failCleanup = true;
    await expectLater(
      client.restoreBackup(_empty),
      throwsA(
        isA<FormatException>().having(
          (e) => e.toString(),
          'message',
          isNot(contains('private-native-detail')),
        ),
      ),
    );
    expect(client.message, isNot(contains('private-native-detail')));
    await expectLater(
      client.saveExclusions('blocked.invalid'),
      throwsFormatException,
    );
    expect(await store.readAsString(), damaged);
    failCleanup = false;
    await client.restoreBackup(_empty);
    expect(client.message, isEmpty);
    await client.saveExclusions('saved.invalid');
    await client.shutdown();
    final restarted = open();
    await restarted.initialize();
    expect(restarted.exclusions, 'saved.invalid');
    expect(restarted.message, isEmpty);
    expect(connections, isEmpty);
  });

  test('only an explicit local choice can enable automatic connection after portable import', () async {
    final client = open();
    await client.restoreBackup(
      jsonEncode({
        'format': 'velum-backup',
        'version': 2,
        'profiles': [
          {'uri': 'trojan://synthetic@local.invalid:443'},
        ],
        'settings': {'autoConnect': true, 'mtu': 1350},
        'exclusions': 'global.invalid',
      }),
    );
    expect(client.settings['autoConnect'], isFalse);
    await client.shutdown();
    final first = open();
    await first.initialize();
    expect(first.settings['autoConnect'], isFalse);
    expect(first.settings['mtu'], 1350);
    expect(connections, isEmpty);
    await first.saveSettings({'autoConnect': true});
    await first.shutdown();
    final second = open();
    await second.initialize();
    expect(second.settings['autoConnect'], isTrue);
    expect(connections.single['exclusions'], ['global.invalid']);
    expect(connections.single['settings']['mtu'], 1350);
  });

  test('a restored local document needs fresh consent and cannot revive app identities on restart', () async {
    final client = open();
    // Even a local file given a backup marker is untrusted on import.
    final backup = jsonEncode({
      'format': 'velum-backup',
      'version': 2,
      'subscriptions': [_source.toJson(local: true)],
      'profiles': [_node.toJson()],
      'settings': {'autoConnect': true},
      'exclusions': 'global.invalid',
    });
    await client.restoreBackup(backup);
    await client.shutdown();
    final persisted = await store.readAsString();
    expect(persisted, isNot(contains('androidAppScope')));
    expect(persisted, isNot(contains(_scope.identities.keys.single)));
    expect(persisted, isNot(contains(_scope.identities.values.single)));
    final restarted = open();
    await restarted.initialize();
    final source = restarted.subscriptions.single;
    expect(source.approvedRouting, isNull);
    expect(source.suggestedRouting!.rules, _policy.rules);
    expect(restarted.exclusions, 'global.invalid');
    expect(restarted.settings['autoConnect'], isFalse);
    expect(connections, isEmpty);
    await restarted.reconnect();
    expect(connections.single['exclusions'], ['global.invalid']);
    expect(connections.single['settings']['rules'], isEmpty);
    expect(connections.single.containsKey('androidAppScope'), isFalse);
    connections.clear();
    await restarted.setSubscriptionRouting(source, enabled: true);
    await restarted.reconnect();
    expect(connections.single.containsKey('androidAppScope'), isFalse);
    expect(connections.single['settings']['rules'], _policy.rules);
    expect(connections.single['exclusions'], isEmpty);
  });
}
