import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';
import 'package:velum/subscription_routing.dart';

const _server = Profile(
  'trojan://synthetic@node.invalid:443',
  'Node',
  id: 'node',
  subscriptionId: 'A',
);
const _block = {
  'type': 'domain',
  'value': 'blocked.invalid',
  'action': 'block',
};
const _tcp = {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'};
const _udp = {'type': 'protocol', 'value': 'udp', 'action': 'proxy'};
const _provider = RouteProfile('Xray', 'rules', [
  {'type': 'domain', 'value': 'first.invalid', 'action': 'direct'},
  _block,
  {'type': 'domain', 'value': 'last.invalid', 'action': 'direct'},
  _tcp,
  _udp,
]);

void main() {
  if (!Platform.isLinux && !Platform.isWindows) return;
  late VelumClient client;
  late File store;
  late String app;
  late String digest;
  late bool guard;
  Object? lease;
  Object? owner;
  String? serviceMode;
  late bool pending;
  late bool running;
  void Function()? beforeStatus;
  final connects = <Map<String, dynamic>>[];

  String hash(List<Map<String, String>> rules) => subscriptionRuleDigest(
    RouteProfile('Xray', 'rules', rules),
    client.geoRevision,
  );
  SourceAppPolicy choice(SourceAppMode mode) => SourceAppPolicy(mode, [app]);
  Subscription getSource() => client.subscriptions.single;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp(
      'velum-source-apps-',
    );
    addTearDown(() => directory.delete(recursive: true));
    store = File('${directory.path}/profiles.json');
    app = Platform.isWindows
        ? 'browser.exe'
        : await File(Platform.resolvedExecutable).resolveSymbolicLinks();
    connects.clear();
    beforeStatus = null;
    guard = true;
    lease = 2;
    owner = null;
    serviceMode = null;
    pending = false;
    running = false;
    digest = '';
    client =
        VelumClient(
            directory: directory,
            proxyManager: UnsupportedSystemProxyManager(
              configDirectory: directory,
              reason: 'Isolated test',
            ),
            daemonRequest: (method, body) async {
              switch (method) {
                case 'connect':
                  connects.add(body!);
                  running = true;
                case 'status':
                  beforeStatus?.call();
                  break;
                default:
                  throw StateError(method);
              }
              return {
                'state': running ? 'running' : 'disconnected',
                'mode': 'tun',
                'profileSourceSupported': true,
                'connectionPending': pending,
                'processRouteGuard': guard,
                if (Platform.isWindows) 'windowsTunOwnerVersion': 2,
                'linuxTunUdpLease': true,
                'linuxTunUdpLeaseVersion': ?lease,
                'serviceMode': ?serviceMode,
                'linuxServiceOwnerVersion': ?owner,
                'activeRuleDigest': running ? digest : '',
                if (running) ...{
                  'activeProfile': _server.fingerprint,
                  'activeSource':
                      '559aead08264d579', // First eight SHA-256 bytes of A.
                },
              };
            },
          )
          ..profiles.add(_server)
          ..subscriptions.add(
            const Subscription(
              id: 'A',
              url: 'https://feed.invalid/A',
              title: 'A',
              fullXray: true,
              suggestedRouting: _provider,
              approvedRouting: _provider,
            ),
          )
          ..settings['mode'] = 'tun'
          ..exclusions = 'global.invalid';
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
    await client.refresh();
    expect(client.supportsProcessRouteGuard, isTrue);
  });

  test(
    'direct is local and only the effective digest identifies the session',
    () async {
      final original = jsonEncode(client.settings);
      final before = getSource();
      await client.setSourceApps(before, choice(SourceAppMode.direct));
      expect(getSource().sourceApps.processes, [app]);
      expect(getSource().approvedRouting!.rules, _provider.rules);
      expect(store.readAsStringSync(), contains(jsonEncode(app)));
      expect(client.exportBackup(), isNot(contains(jsonEncode(app))));
      await expectLater(
        client.setSourceApps(before, const SourceAppPolicy.provider()),
        throwsFormatException,
      );

      final expected = [
        ..._provider.rules.take(2),
        {'type': 'process', 'value': app, 'action': 'direct'},
        ..._provider.rules.skip(2),
      ];
      digest = hash(expected);
      await client.reconnect();
      expect(connects.single['settings']['rules'], expected);
      expect(
        connects.single['requireWindowsTunOwnerVersion'],
        Platform.isWindows ? 2 : null,
      );
      expect(
        connects.single['requireLinuxTunUdpLease'],
        Platform.isLinux ? true : null,
      );
      expect(
        connects.single['requireLinuxTunUdpLeaseVersion'],
        Platform.isLinux ? 2 : null,
      );
      expect(connects.single, isNot(contains('requireProcessRouteGuard')));
      expect(connects.single['exclusions'], isEmpty);
      expect(client.activeProfileMismatch, isFalse);
      expect(client.usingSubscriptionRouting, isTrue);
      digest = hash(_provider.rules);
      await client.refresh();
      expect(client.activeProfileMismatch, isTrue);
      expect(jsonEncode(client.settings), original);
      expect(client.exclusions, 'global.invalid');
      expect(getSource().approvedRouting!.rules, _provider.rules);
    },
  );

  test('only keeps blocks and routes other traffic directly', () async {
    await client.setSourceApps(getSource(), choice(SourceAppMode.only));
    final expected = [
      _block,
      {'type': 'process', 'value': app, 'action': 'proxy'},
      {..._tcp, 'action': 'direct'},
      {..._udp, 'action': 'direct'},
    ];
    digest = hash(expected);
    await client.reconnect();
    expect(connects.single['requireProcessRouteGuard'], isTrue);
    expect(
      connects.single['requireWindowsTunOwnerVersion'],
      Platform.isWindows ? 2 : null,
    );
    expect(
      connects.single['requireLinuxTunUdpLease'],
      Platform.isLinux ? true : null,
    );
    expect(
      connects.single['requireLinuxTunUdpLeaseVersion'],
      Platform.isLinux ? 2 : null,
    );
    expect(connects.single['settings']['rules'], expected);
    expect(connects.single['exclusions'], isEmpty);
    expect(client.activeProfileMismatch, isFalse);
    await expectLater(
      client.setSourceApps(getSource(), const SourceAppPolicy.provider()),
      throwsFormatException,
    );
    expect(getSource().sourceApps.mode, SourceAppMode.only);
  });

  test('proxy mode cannot authorize a TUN exception', () async {
    client.settings['mode'] = 'proxy';
    await expectLater(
      client.setSourceApps(getSource(), choice(SourceAppMode.direct)),
      throwsFormatException,
    );
    expect(getSource().sourceApps.mode, SourceAppMode.provider);
    expect(connects, isEmpty);
  });

  test('returning to provider removes the local exception from storage and connect', () async {
    await client.setSourceApps(getSource(), choice(SourceAppMode.direct));
    await client.setSourceApps(getSource(), const SourceAppPolicy.provider());
    expect(store.readAsStringSync(), isNot(contains(jsonEncode(app))));
    digest = hash(_provider.rules);
    await client.reconnect();
    expect(connects.single['settings']['rules'], _provider.rules);
    expect(connects.single, isNot(contains('requireLinuxTunUdpLease')));
    expect(connects.single, isNot(contains('requireWindowsTunOwnerVersion')));
    expect(connects.single, isNot(contains('requireProcessRouteGuard')));
    expect(client.activeProfileMismatch, isFalse);
  });

  test(
    'pending session discovered during save vetoes a direct exception',
    () async {
      pending = true;
      await expectLater(
        client.setSourceApps(getSource(), choice(SourceAppMode.direct)),
        throwsFormatException,
      );
      expect(getSource().sourceApps.mode, SourceAppMode.provider);
      expect(connects, isEmpty);
    },
  );

  if (Platform.isLinux) {
    test('legacy systemd still connects without process rules', () async {
      serviceMode = 'systemd';
      await client.reconnect();
      expect(connects.single, isNot(contains('requireLinuxTunUdpLease')));
    });

    for (final mode in [SourceAppMode.direct, SourceAppMode.only]) {
      test('systemd requires owner v1 for ${mode.name}', () async {
        serviceMode = 'systemd';
        for (final version in [null, 1.0, '1', 2]) {
          owner = version;
          await client.refresh();
          await expectLater(
            client.setSourceApps(getSource(), choice(mode)),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                VelumClient.linuxServiceOwnerNotice,
              ),
            ),
          );
          expect(getSource().sourceApps.mode, SourceAppMode.provider);
        }
        owner = 1;
        await client.refresh();
        await client.setSourceApps(getSource(), choice(mode));
        owner = null;
        await client.reconnect();
        expect(connects, isEmpty);
        expect(client.message, VelumClient.linuxServiceOwnerNotice);
        owner = 1;
        await client.refresh();
        await client.reconnect();
        expect(connects.single['requireLinuxTunUdpLeaseVersion'], 2);
        expect(
          connects.single,
          isNot(contains('requireLinuxServiceOwnerVersion')),
        );
      });


      test(
        'legacy daemon blocks ${mode.name} on save and connect, allows removal',
        () async {
          lease = null;
          await expectLater(
            client.setSourceApps(getSource(), choice(mode)),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                VelumClient.linuxTunUdpLeaseNotice,
              ),
            ),
          );
          expect(getSource().sourceApps.mode, SourceAppMode.provider);
          lease = 2;
          await client.refresh();
          await client.setSourceApps(getSource(), choice(mode));
          lease = false;
          await client.reconnect();
          expect(connects, isEmpty);
          expect(client.message, VelumClient.linuxTunUdpLeaseNotice);
          await client.setSourceApps(
            getSource(),
            const SourceAppPolicy.provider(),
          );
          expect(getSource().sourceApps.mode, SourceAppMode.provider);
        },
      );
    }
  }

  test('guard lost after last poll prevents saving only', () async {
    guard = false;
    await expectLater(
      client.setSourceApps(getSource(), choice(SourceAppMode.only)),
      throwsFormatException,
    );
    expect(getSource().sourceApps.mode, SourceAppMode.provider);
    expect(connects, isEmpty);
  });

  test(
    'guard lost after approval prevents connect including global fallback',
    () async {
      await client.setSourceApps(getSource(), choice(SourceAppMode.only));
      guard = false;
      await client.reconnect();
      expect(connects, isEmpty);
      expect(client.running, isFalse);
      expect(getSource().sourceApps.mode, SourceAppMode.only);
    },
  );

  Future<VelumClient> reload() async {
    final restored = VelumClient(
      directory: store.parent,
      daemonRequest: client.daemonRequest,
      proxyManager: UnsupportedSystemProxyManager(
        configDirectory: store.parent,
        reason: 'Isolated test',
      ),
    );
    addTearDown(() async {
      await restored.shutdown();
      restored.dispose();
    });
    await restored.initialize();
    return restored;
  }

  test('a mis-cased app field cannot restore direct exceptions', () async {
    client.settings['autoConnect'] = true;
    await client.setSourceApps(getSource(), choice(SourceAppMode.only));
    final input = (await store.readAsString()).replaceFirst(
      '"sourceApps":',
      '"SourceApps":',
    );
    expect(input, contains('"SourceApps":'));
    await store.writeAsString(input);
    final restored = await reload();
    expect(restored.profiles, isEmpty);
    expect(restored.message, contains('выбор приложений'));
    expect(connects, isEmpty);
    expect(await store.readAsString(), input);
  });

  test('ambiguous backup fields leave the active selection intact', () async {
    await client.setSourceApps(getSource(), choice(SourceAppMode.only));
    final before = await store.readAsString();
    final backup = client.exportBackup().replaceFirst(
      '{',
      '{"settings":{},',
    );
    await expectLater(client.restoreBackup(backup), throwsFormatException);
    expect(getSource().sourceApps.mode, SourceAppMode.only);
    expect(await store.readAsString(), before);
    expect(connects, isEmpty);
  });

  test(
    'local restart keeps the choice, portable restore cannot authorize it',
    () async {
      await client.setSourceApps(getSource(), choice(SourceAppMode.only));
      final data = jsonDecode(store.readAsStringSync()) as Map<String, dynamic>;
      final restored = await reload();
      expect(restored.subscriptions.single.sourceApps.mode, SourceAppMode.only);
      expect(restored.subscriptions.single.sourceApps.processes, [app]);
      await restored.restoreBackup(
        jsonEncode({...data, 'format': 'velum-backup'}),
      );
      expect(restored.subscriptions.single.approvedRouting, isNull);
      expect(
        restored.subscriptions.single.sourceApps.mode,
        SourceAppMode.provider,
      );
      expect(connects, isEmpty);
    },
  );

  test(
    'replacing approval during the final status read cancels the write',
    () async {
      final old = getSource();
      beforeStatus = () {
        client.subscriptions[0] = old.copyWith(replaceApproval: true);
      };
      await expectLater(
        client.setSourceApps(old, choice(SourceAppMode.only)),
        throwsFormatException,
      );
      expect(getSource().approvedRouting, isNull);
      expect(getSource().sourceApps.mode, SourceAppMode.provider);
      expect(store.existsSync(), isFalse);
    },
  );

  test('revocation while connecting cannot send a stale direct rule', () async {
    await client.setSourceApps(getSource(), choice(SourceAppMode.direct));
    beforeStatus = () {
      client.subscriptions[0] = getSource().copyWith(replaceApproval: true);
    };
    await client.reconnect();
    expect(connects, isEmpty);
    expect(getSource().approvedRouting, isNull);
  });

  test(
    'switching to proxy cannot silently drop or reuse an app policy',
    () async {
      await client.setSourceApps(getSource(), choice(SourceAppMode.direct));
      await client.saveSettings({'mode': 'proxy'});
      await client.reconnect();
      expect(connects, isEmpty);
      expect(client.message, contains('TUN'));
      expect(getSource().sourceApps.mode, SourceAppMode.direct);
    },
  );
}
