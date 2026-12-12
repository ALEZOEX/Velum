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
  for (final android in [true, false]) {
    for (final result in ['ok', 'error', 'stale', 'different', 'missingGeo']) {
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
        final rules = result == 'missingGeo'
            ? [
                {'type': 'geoip', 'action': 'direct', 'value': 'test'},
              ]
            : RoutePreset.except.expand('example.org');
        Future<Map<String, dynamic>> request(
          String method,
          Map<String, dynamic>? value,
        ) async {
          if (method == 'status') return previous;
          if (method == 'disconnect') return {'state': 'disconnected'};
          if (method == 'geodata') return {'entries': []};
          expect(method, 'connect');
          expect(value!['uri'], server.uri);
          expect(value['settings']['rules'], rules);
          expect(value['settings'].containsKey('routeProfiles'), isFalse);
          called.complete();
          await finish.future;
          if (result == 'error') {
            throw const FormatException('preflight failed');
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
        if (result != 'missingGeo') {
          await called.future;
          expect(client.settings['routeProfile'], defaultRouteProfile);
          if (result == 'stale') {
            final stop = client.disconnect();
            finish.complete();
            await stop;
            expect(client.running, isFalse);
          } else {
            finish.complete();
          }
        }
        expect(await pending, result == 'ok');
        if (result == 'error' || result == 'missingGeo') {
          expect(client.running, isTrue);
        }
        expect(called.isCompleted, result != 'missingGeo');
        final saved = jsonDecode(client.exportBackup())['settings'];
        expect(
          saved['routeProfile'],
          result == 'ok' ? 'Policy' : defaultRouteProfile,
        );
        expect(saved['rules'], result == 'ok' ? rules : []);
      });
    }
  }
}
