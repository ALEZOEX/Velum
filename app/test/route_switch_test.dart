import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_preset.dart';
import 'package:velum/route_profiles.dart';

void main() {
  test('presets keep explicit first match and forbid unknown names in direct fallback', () {
    expect(RoutePreset.tunnel.expand('').map((r) => r['value']), [
      'tcp',
      'udp',
    ]);
    final direct = RoutePreset.except.expand(
      'EXAMPLE.ORG, 192.0.2.1\n2001:db8::/32',
    );
    expect(direct.map((r) => r['type']), [
      'domain',
      'ip',
      'cidr',
      'protocol',
      'protocol',
    ]);
    expect(direct.map((r) => r['action']), [
      'direct',
      'direct',
      'direct',
      'proxy',
      'proxy',
    ]);
    expect(() => RoutePreset.only.expand('example.org'), throwsFormatException);
    expect(() => RoutePreset.only.expand(''), throwsFormatException);
    expect(
      RoutePreset.only.expand('192.0.2.2 2001:db8::2').map((r) => r['action']),
      ['proxy', 'proxy', 'direct', 'direct'],
    );
  });
  const server = Profile('socks5://example.org:443', 'test', id: 'local');
  test('broad direct is visible even under a misleading profile name', () {
    for (final value in [
      '0.0.0.0/0',
      '::/0',
      '0.0.0.0/00',
      'tcp',
      'udp',
      '1-65535',
    ]) {
      final row = {
        'value': value,
        'type': value.contains('/')
            ? 'cidr'
            : value.contains('-')
            ? 'port'
            : 'protocol',
        'action': 'direct',
      };
      expect(hasBroadDirect([row]), isTrue);
      expect(
        routeImpact(RouteProfile('Все через VPN', 'rules', [row]), ''),
        contains('раскрыть'),
      );
    }
  });

  test(
    'confirmed policy survives a failed write in memory until repaired',
    () async {
      final parent = await Directory.systemTemp.createTemp('velum-applied');
      final path = File('${parent.path}/data');
      await path.create();
      final client = VelumClient(
        directory: Directory(path.path),
        daemonRequest: (_, _) async => {
          'activeProfile': server.fingerprint,
          'state': 'running',
          'mode': 'proxy',
        },
      );
      addTearDown(() async {
        client.dispose();
        await parent.delete(recursive: true);
      });
      client.profiles.add(server);
      client.settings['routeProfiles'] = [
        RouteProfile(
          'Policy',
          'rules',
          RoutePreset.only.expand('192.0.2.2'),
        ).toJson(),
      ];
      await client.refresh();
      expect(await client.switchRoutingProfile('Policy'), isFalse);
      await client.refresh();
      expect(client.routeSaveWarning, contains('Policy'));
      expect(client.settings['routeProfile'], 'Policy');
      expect(
        client.settings['routeProfiles'].single['name'],
        defaultRouteProfile,
      );
      await path.delete();
      expect(await client.switchRoutingProfile(defaultRouteProfile), isTrue);
      expect(client.routeSaveWarning, isEmpty);
      expect(client.settings['routeProfile'], defaultRouteProfile);
    },
  );
  for (final phase in ['initial', 'preflight', 'response']) {
    test('route switch rejects a different service mode at $phase', () async {
      final dir = await Directory.systemTemp.createTemp('velum-mode');
      var statuses = 0;
      var connects = 0;
      final client = VelumClient(
        directory: dir,
        daemonRequest: (method, body) async {
          if (method == 'status') statuses++;
          if (method == 'connect') connects++;
          final mismatch =
              phase == 'initial' ||
              (phase == 'preflight' && statuses > 1) ||
              (phase == 'response' && connects > 0);
          return {
            'activeProfile': server.fingerprint,
            'state': 'running',
            'mode': mismatch ? 'tun' : 'proxy',
          };
        },
      );
      addTearDown(() async {
        client.dispose();
        await dir.delete(recursive: true);
      });
      client.profiles.add(server);
      await client.saveSettings({
        'routeProfiles': [
          RouteProfile('Safe', 'rules', RoutePreset.tunnel.expand('')).toJson(),
        ],
      });
      await client.refresh();
      if (phase == 'initial') {
        await expectLater(
          client.switchRoutingProfile('Safe'),
          throwsFormatException,
        );
      } else {
        expect(await client.switchRoutingProfile('Safe'), isFalse);
      }
      expect(client.running, isTrue);
      expect(client.mode, 'tun');
      expect(client.settings['routeProfile'], defaultRouteProfile);
      expect(connects, phase == 'response' ? 1 : 0);
    });
  }
  for (final android in [true, false]) {
    for (final result in [
      'ok',
      'error',
      'stale',
      'different',
      'reconnecting',
      'retryError',
      'committedOffline',
      'invalidScope',
      'retryDifferent',
      'retryPollOnly',
      'missingGeo',
      'theme',
      'dns',
    ]) {
      if (android && result == 'stale') continue;
      test('policy replacement android=$android result=$result', () async {
        final directory = await Directory.systemTemp.createTemp('velum-policy');
        final previous = {
          'state': 'running',
          'activeProfile': server.fingerprint,
          'mode': android ? 'tun' : 'proxy',
        };
        final called = Completer<void>();
        final finish = Completer<void>();
        final retry = {
          ...previous,
          'state': 'reconnecting',
          'serviceMode': android ? 'android' : 'desktop',
          'error': '',
        };
        final rules = result == 'missingGeo'
            ? [
                {'type': 'geoip', 'action': 'direct', 'value': 'test'},
              ]
            : RoutePreset.except.expand('example.org');
        Future<Map<String, dynamic>> request(
          String method,
          Map<String, dynamic>? value,
        ) async {
          if (method == 'status') {
            if (result == 'retryPollOnly' && called.isCompleted) return retry;
            return previous;
          }
          if (method == 'disconnect') return {'state': 'disconnected'};
          if (method == 'geodata') return {'entries': []};
          expect(method, 'connect');
          expect(value!['uri'], server.uri);
          expect(value['settings']['rules'], rules);
          expect(value['settings'].containsKey('routeProfiles'), isFalse);
          called.complete();
          await finish.future;
          if (result == 'error' || result == 'retryPollOnly') {
            throw const FormatException('preflight failed');
          }
          if (result == 'reconnecting') return retry;
          if (result == 'retryError') return {...retry, 'error': 'failed'};
          if (result == 'committedOffline' || result == 'invalidScope') {
            return {
              ...retry,
              'error': 'Нет доступной сети.',
              'activeSource': 'local',
              'requestCommitted': true,
              if (result == 'invalidScope') 'scopeInvalid': true,
            };
          }
          if (result == 'retryDifferent') {
            return {...retry, 'activeProfile': 'other'};
          }
          if (result == 'different') {
            return {...previous, 'activeProfile': 'other'};
          }
          return previous;
        }

        final client = android
            ? VelumClient.android(directory: directory, request: request)
            : VelumClient(directory: directory, daemonRequest: request);
        addTearDown(() async {
          client.dispose();
          await directory.delete(recursive: true);
        });
        client.profiles.add(server);
        await client.saveSettings({
          'routeProfiles': [RouteProfile('Policy', 'rules', rules).toJson()],
        });
        await client.refresh();
        final pending = client.switchRoutingProfile('Policy');
        final applied = result == 'ok' ||
            result == 'theme' ||
            (android && (result == 'reconnecting' || result == 'committedOffline'));
        if (result != 'missingGeo') {
          await called.future;
          expect(client.settings['routeProfile'], defaultRouteProfile);
          if (result == 'theme') await client.saveSettings({'theme': 'dark'});
          if (result == 'dns') await client.saveSettings({'dns': '9.9.9.9'});
          if (result == 'stale') {
            final stop = client.disconnect();
            finish.complete();
            await stop;
            expect(client.running, isFalse);
          } else {
            finish.complete();
          }
        }
        expect(await pending, applied);
        if (android && result == 'committedOffline') {
          expect(client.message, 'Нет доступной сети.');
          expect(client.running, isFalse);
        }
        if (android && (result == 'reconnecting' || result == 'retryPollOnly')) {
          expect(client.state, 'reconnecting');
          await client.refresh();
          expect(client.running, result == 'reconnecting');
        }
        if (result == 'error' || result == 'missingGeo') {
          expect(client.running, isTrue);
        }
        expect(called.isCompleted, result != 'missingGeo');
        final saved = jsonDecode(client.exportBackup())['settings'];
        expect(saved['routeProfile'], applied ? 'Policy' : defaultRouteProfile);
        if (result == 'theme') expect(saved['theme'], 'dark');
        if (result == 'dns') {
          expect(saved['dns'], '9.9.9.9');
          expect(client.routeSaveWarning, contains('Policy'));
        }
        expect(saved['rules'], applied ? rules : []);
      });
    }
  }
}
