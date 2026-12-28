import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

const _server = Profile('socks5://one.invalid:443', 'One', id: 'one');
const _process = {'type': 'process', 'value': 'Game.exe', 'action': 'block'};
const _policy = RouteProfile('Game', 'rules', [_process]);
const _provider = RouteProfile('Xray', 'rules', [
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);

class _WindowsClient extends VelumClient {
  _WindowsClient({
    required super.directory,
    required super.daemonRequest,
    required super.proxyManager,
  });

  @override
  bool get usesWindowsService => true;
}

void main() {
  late VelumClient client;
  final calls = <String>[];
  final connects = <Map<String, dynamic>>[];
  Object? owner;
  late bool downgrade, guard, running;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('velum-owner');
    calls.clear();
    connects.clear();
    owner = 2;
    guard = true;
    downgrade = running = false;
    client = _WindowsClient(
      directory: dir,
      proxyManager: UnsupportedSystemProxyManager(
        configDirectory: dir,
        reason: 'Isolated test',
      ),
      daemonRequest: (method, body) async {
        calls.add(method);
        if (method == 'connect') {
          connects.add(body!);
          if (downgrade) owner = null;
        } else if (method != 'status') {
          throw StateError(method);
        }
        return {
          'state': running ? 'running' : 'disconnected',
          'mode': 'tun',
          if (running) 'activeProfile': _server.fingerprint,
          'linuxTunUdpLeaseVersion': 2,
          'windowsTunOwnerVersion': ?owner,
          'processRouteGuard': guard,
          'profileSourceSupported': true,
          'connectionPending': false,
          'activeRuleDigest': '',
          if (downgrade && method == 'connect') 'error': 'Unknown field',
        };
      },
    )..profiles.add(_server);
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
      await dir.delete(recursive: true);
    });
    client.settings['mode'] = 'tun';
    await client.refresh();
    calls.clear();
  });

  void expectOwner(Map<String, dynamic> body) {
    expect(body['requireWindowsTunOwnerVersion'], 2);
    expect(body, isNot(contains('requireLinuxTunUdpLease')));
    expect(body, isNot(contains('requireLinuxTunUdpLeaseVersion')));
  }

  for (final invalid in <Object?>[null, true, '2', 2.0, 1, 3]) {
    test('manual TUN rejects owner ${invalid.runtimeType} $invalid', () async {
      client.settings.addAll({
        'routeMode': 'rules',
        'rules': [_process],
      });
      owner = invalid;
      await client.reconnect();
      expect(calls, ['status']);
      expect(client.message, VelumClient.windowsTunOwnerNotice);
      expect(client.settings['rules'], [_process]);
    });
  }

  for (final stale in [false, true]) {
    test(
      'live switch keeps the old policy on downgrade (stale=$stale)',
      () async {
        running = true;
        client.settings['routeProfiles'] = [_policy.toJson()];
        await client.refresh();
        calls.clear();
        downgrade = stale;
        if (!stale) owner = null;
        expect(await client.switchRoutingProfile(_policy.name), isFalse);
        expect(calls, ['status', if (stale) 'connect']);
        if (stale) {
          expectOwner(connects.single);
          expect(connects.single['settings']['rules'], [_process]);
        }
        expect(client.running, isTrue);
        expect(client.activeProfile, _server.fingerprint);
        expect(client.settings['routeProfile'], defaultRouteProfile);
        expect(client.message, VelumClient.windowsTunOwnerNotice);
      },
    );
  }

  for (final mode in [SourceAppMode.direct, SourceAppMode.only]) {
    test(
      '${mode.name} checks fresh service and allows removal after downgrade',
      () async {
        client.profiles[0] = const Profile(
          'socks5://one.invalid:443',
          'One',
          id: 'one',
          subscriptionId: 'A',
        );
        client.subscriptions.add(
          const Subscription(
            id: 'A',
            url: 'https://feed.invalid/A',
            title: 'A',
            fullXray: true,
            suggestedRouting: _provider,
            approvedRouting: _provider,
          ),
        );
        final choice = SourceAppPolicy(mode, ['Game.exe'], windows: true);
        owner = null;
        await expectLater(
          client.setSourceApps(client.subscriptions.single, choice),
          throwsFormatException,
        );
        owner = 2;
        await client.refresh();
        await client.setSourceApps(client.subscriptions.single, choice);
        owner = null;
        await client.reconnect();
        expect(connects, isEmpty);
        expect(client.message, VelumClient.windowsTunOwnerNotice);
        expect(client.subscriptions.single.sourceApps.mode, mode);
        owner = 2;
        guard = false;
        if (mode == SourceAppMode.only) {
          await client.reconnect();
          expect(connects, isEmpty);
          expect(client.message, contains('Выбранные'));
          guard = true;
        }
        await client.reconnect();
        expectOwner(connects.single);
        expect(
          connects.single['requireProcessRouteGuard'],
          mode == SourceAppMode.only ? true : null,
        );
        owner = null;
        await client.refresh();
        await client.setSourceApps(
          client.subscriptions.single,
          const SourceAppPolicy.provider(),
        );
        expect(
          client.subscriptions.single.sourceApps.mode,
          SourceAppMode.provider,
        );
      },
    );
  }

  test('legacy service accepts global, proxy and ordinary TUN rules', () async {
    owner = null;
    client.settings['rules'] = [_process];
    await client.reconnect();
    expect(connects.single['settings']['rules'], isEmpty);
    client.settings.addAll({'mode': 'proxy', 'routeMode': 'rules'});
    await client.reconnect();
    expect(connects.last['settings']['rules'], [_process]);
    client.settings.addAll({
      'mode': 'tun',
      'rules': [
        {'type': 'protocol', 'value': 'udp', 'action': 'direct'},
      ],
    });
    await client.reconnect();
    expect(calls, ['connect', 'connect', 'connect']);
    for (final body in connects) {
      expect(body, isNot(contains('requireWindowsTunOwnerVersion')));
      expect(body, isNot(contains('requireLinuxTunUdpLeaseVersion')));
    }
  });
}
