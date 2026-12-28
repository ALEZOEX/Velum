import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

const _current = Profile('socks5://one.invalid:443', 'One', id: 'one');
const _candidate = Profile('socks5://two.invalid:443', 'Two', id: 'two');
const _process = {'type': 'process', 'value': '/opt/game', 'action': 'block'};
const _policy = RouteProfile('Game', 'rules', [_process]);

void main() {
  if (!Platform.isLinux) return;
  late VelumClient client;
  final calls = <String>[];
  final connects = <Map<String, dynamic>>[];
  Object? lease;
  late bool downgrade;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('velum-udp-lease');
    calls.clear();
    connects.clear();
    lease = 2;
    downgrade = false;
    client = VelumClient(
      directory: dir,
      proxyManager: UnsupportedSystemProxyManager(
        configDirectory: dir,
        reason: 'Isolated test',
      ),
      daemonRequest: (method, body) async {
        calls.add(method);
        if (method == 'connect') {
          connects.add(body!);
          if (downgrade) lease = null;
        } else if (method != 'status') {
          throw StateError(method);
        }
        return {
          'state': 'running',
          'mode': 'tun',
          'activeProfile': _current.fingerprint,
          'linuxTunUdpLease': true,
          'linuxTunUdpLeaseVersion': ?lease,
          if (downgrade && method == 'connect')
            'error': 'Некорректное тело запроса',
        };
      },
    )..profiles.addAll([_current, _candidate]);
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
      await dir.delete(recursive: true);
    });
    client.settings['mode'] = 'tun';
    client.settings['routeProfiles'] = [_policy.toJson()];
    await client.refresh();
    calls.clear();
  });

  void expectPreserved() {
    expect(client.running, isTrue);
    expect(client.selected, 0);
    expect(client.activeProfile, _current.fingerprint);
    expect(client.settings['routeProfile'], defaultRouteProfile);
    expect(client.message, VelumClient.linuxTunUdpLeaseNotice);
  }

  test(
    'missing capability vetoes live policy switch before replacement',
    () async {
      lease = null;
      expect(await client.switchRoutingProfile(_policy.name), isFalse);
      expect(calls, ['status']);
      expectPreserved();
    },
  );

  test(
    'live policy switch checks and sends the target process rules',
    () async {
      expect(await client.switchRoutingProfile(_policy.name), isTrue);
      expect(calls, ['status', 'connect']);
      expect(connects.single['requireLinuxTunUdpLease'], isTrue);
      expect(connects.single['requireLinuxTunUdpLeaseVersion'], 2);
      expect(connects.single['settings']['rules'], [_process]);
    },
  );

  for (final invalid in <Object?>[null, true, '2', 2.0, 0, 3]) {
    test('rejects lease ${invalid.runtimeType} $invalid', () async {
      client.settings.addAll({
        'routeMode': 'rules',
        'rules': [_process],
      });
      lease = invalid;
      await client.activateProfile(1);
      expect(calls, ['status']);
      expectPreserved();
    });
  }

  for (final stale in [false, true]) {
    test(
      'manual process rule keeps previous server on rejection (stale=$stale)',
      () async {
        client.settings.addAll({
          'routeMode': 'rules',
          'rules': [_process],
        });
        lease = stale ? 2 : 1;
        downgrade = stale;
        await client.activateProfile(1);
        expect(calls, ['status', if (stale) 'connect']);
        if (stale) {
          expect(connects.single['requireLinuxTunUdpLease'], isTrue);
          expect(
            connects.single['requireLinuxTunUdpLeaseVersion'],
            2,
          );
          expect(connects.single, isNot(contains('requireProcessRouteGuard')));
        }
        expectPreserved();
      },
    );
  }

  test('legacy service accepts global, proxy and ordinary TUN rules', () async {
    lease = null;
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
      expect(body, isNot(contains('requireLinuxTunUdpLease')));
      expect(body, isNot(contains('requireLinuxTunUdpLeaseVersion')));
    }
  });
}
