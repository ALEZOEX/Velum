import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

RouteRule rule(String type, String value, [String action = 'direct']) => {
  'type': type,
  'value': value,
  'action': action,
};

void main() {
  test(
    'only typed criteria, supported protocols and explicit actions pass',
    () {
      for (final row in [
        rule('domain', '.example.org'),
        rule('domain', 'xn--e1afmkfd.xn--p1ai'),
        rule('ip', '192.0.2.1'),
        rule('ip', '2001:db8::1'),
        rule('cidr', '2001:db8::/32'),
        rule('port', '1-65535'),
        rule('port', '443'),
        rule('process', 'app.exe'),
        rule('process', '/opt/My App/app'),
        for (final protocol in routeProtocols) rule('protocol', protocol),
      ]) {
        expect(validateRouteRule(row, android: false)['type'], row['type']);
      }
      for (final row in [
        rule('domain', '*.invalid'),
        rule('domain', 'https://example.org'),
        rule('domain', 'bad..org'),
        rule('domain', '-name.org'),
        rule('domain', '1.2.3.4'),
        rule('cidr', '192.0.2.1/33'),
        rule('cidr', '2001:db8::/129'),
        rule('cidr', '192.0.2.1'),
        rule('ip', 'fe80::1%em0'),
        rule('ip', '192.0.2.1/24'),
        rule('port', '0'),
        rule('port', '65536'),
        rule('port', '-1'),
        rule('port', '42-21'),
        rule('port', '80,90'),
        rule('protocol', 'dns'),
        rule('protocol', 'socks'),
        rule('ip', '192.0.2.3', 'allow'),
        rule('process', 'https://a.com'),
        rule('process', 'user@host'),
        rule('process', '/tmp/../secret'),
        rule('process', 'Bearer ABC'),
        rule('process', 'token=value'),
        rule('process', 'a\nb'),
        rule('geosite', 'BAD'),
        rule('geoip', '../data'),
        rule('unknown', 'anything'),
        {...rule('ip', '192.0.2.4'), 'token': 'secret'},
      ]) {
        expect(
          () => validateRouteRule(row, android: false, stored: true),
          throwsFormatException,
          reason: row.toString(),
        );
      }
      expect(
        () => validateRouteRule(rule('process', 'browser'), android: true),
        throwsFormatException,
      );
      expect(
        () => routeRules(List.filled(501, rule('port', '443')), android: true),
        throwsFormatException,
      );
    },
  );

  test('first match, domain boundaries, IP containment and ports', () {
    final rules = routeRules([
      rule('domain', '.EXAMPLE.org', 'block'),
      rule('domain', 'api.example.org'),
      rule('domain', 'example.org', 'block'),
      rule('cidr', '192.0.2.128/25'),
      rule('ip', '192.0.2.129', 'proxy'),
      rule('cidr', '192.0.2.0/24'),
      rule('cidr', '2001:db8:0:1::/64'),
      rule('ip', '2001:db8:0:1::2'),
      rule('port', '1000-1100', 'block'),
      rule('port', '1100'),
      rule('port', '1050-1200'),
      rule('protocol', 'tls'),
      rule('process', 'Browser'),
    ], android: false);
    final warnings = routeWarnings(rules);
    expect(warnings[1], contains('№1'));
    expect(warnings[2], contains('Дубликат'));
    expect(warnings[4], contains('№4'));
    expect(warnings[5], isNull);
    expect(warnings[7], contains('№7'));
    expect(warnings[9], contains('№9'));
    expect(warnings[10], isNull);
    expect(
      previewRoute(rules, domain: 'api.example.org', port: '1100'),
      contains('№1'),
    );
    expect(
      previewRoute(rules, domain: 'notexample.org', ip: '192.0.2.129'),
      contains('№4'),
    );
    expect(previewRoute(rules, ip: '::ffff:192.0.2.127'), contains('№6'));
    expect(previewRoute(rules, ip: '2001:db8:0:1::2'), contains('№7'));
    expect(previewRoute(rules, port: '1100'), contains('№9'));
    expect(previewRoute(rules, port: '1101'), contains('№11'));
    expect(previewRoute(rules, protocol: 'tls'), contains('№12'));
    expect(previewRoute(rules, process: 'Browser'), contains('№13'));
    expect(previewRoute(rules, process: 'browser'), contains('Совпадений нет'));
    expect(
      previewRoute(rules, domain: 'local.invalid', exclusions: 'local.invalid'),
      contains('исключение'),
    );
    expect(() => previewRoute(rules, port: '1-5'), throwsFormatException);
  });

  test(
    'strict import permits legacy JSON but excludes settings and credentials',
    () {
      final sample = {
        'format': 'velum-routing',
        'routeMode': 'rules',
        'rules': [rule('port', '443')],
      };
      final profile = RouteProfile.import(jsonEncode(sample), android: true);
      expect(profile.name, 'Импортированный');
      expect(
        RouteProfile.import(profile.export(), android: true).toJson(),
        profile.toJson(),
      );
      for (final extra in [
        {'systemProxy': true},
        {'url': 'https://example.org'},
        {'token': 'abc'},
        {'dns': 'local'},
        {'name': 'https://example.org'},
        {
          'rules': [rule('process', 'app')],
        },
        {
          'rules': [
            {...rule('ip', '192.0.2.1'), 'password': 'a'},
          ],
        },
        {'format': 'velum-backup'},
        {'routeMode': 'other'},
      ]) {
        expect(
          () => RouteProfile.import(
            jsonEncode({...sample, ...extra}),
            android: true,
          ),
          throwsFormatException,
        );
      }
      expect(
        () => RouteProfile.import('bad private text', android: true),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'safe message',
            isNot(contains('private')),
          ),
        ),
      );
    },
  );

  test('legacy flat rules survive profile changes, restart and service payload filtering', () async {
    final folder = await Directory.systemTemp.createTemp('velum-routing-');
    Map<String, dynamic>? sent;
    var installed = false;
    VelumClient create() => VelumClient.android(
      directory: folder,
      request: (method, body) async {
        if (method == 'geodata') {
          return {
            'entries': [
              {
                'id': 'geoip:a_set',
                'installed': installed,
                'count': 4,
                'size': 96,
                'sha256': 'a' * 64,
                'version': 'f' * 40,
              },
            ],
          };
        }
        if (method == 'connect') sent = body;
        return {'state': method == 'connect' ? 'running' : 'disconnected'};
      },
    );
    final old = {
      'routeMode': 'rules',
      'rules': [rule('domain', 'a.example')],
      'mtu': 1330,
    };
    await File('${folder.path}/profiles.json').writeAsString(
      jsonEncode({
        'version': 2,
        'profiles': [
          {'uri': 'trojan://fake@192.0.2.1:443'},
        ],
        'exclusions': 'local.invalid',
        'settings': old,
      }),
    );
    var client = create();
    addTearDown(() async {
      client.dispose();
      await folder.delete(recursive: true);
    });
    await client.initialize();
    final initial = RoutingProfiles.read(client.settings, android: true);
    expect(initial.active.name, defaultRouteProfile);
    final geo = RouteProfile('Work', 'rules', [
      rule('geoip', 'a_set', 'block'),
    ]);
    final changed = initial.select(geo);
    await expectLater(
      client.saveSettings(changed.patch()),
      throwsFormatException,
    );
    expect(client.settings['rules'], old['rules']);
    installed = true;
    await client.saveSettings(changed.patch());
    await expectLater(
      client.saveSettings(changed.add(geo.copyWith(name: 'WORK')).patch()),
      throwsFormatException,
    );
    client.dispose();
    installed = false;
    client = create();
    await client.initialize();
    expect(client.message, isEmpty);
    expect(client.settings['mtu'], 1330);
    expect(client.exclusions, 'local.invalid');
    expect(client.settings['routeMode'], 'rules');
    expect(client.settings['rules'], geo.rules);
    expect(previewRoute(geo.rules, ip: '192.0.2.1'), contains('геобаз'));
    await client.saveSettings({'theme': 'dark'});
    await client.reconnect();
    expect(sent, isNull);
    expect(client.message, contains('a_set'));
    expect(client.settings['routeMode'], 'rules');
    installed = true;
    await client.reconnect();
    final body = sent!['settings'] as Map;
    expect(body['rules'], geo.rules);
    expect(body.containsKey('routeProfiles'), isFalse);
    expect(body.containsKey('routeProfile'), isFalse);
    expect(jsonEncode(sent), isNot(contains('Work')));
    final loaded = RoutingProfiles.read(client.settings, android: true);
    await client.saveSettings(loaded.select(loaded.others.single).patch());
    expect(client.settings['rules'], old['rules']);
  });

  test(
    'unusable legacy rows survive locally and can be repaired individually',
    () async {
      final folder = await Directory.systemTemp.createTemp(
        'velum-legacy-routing-',
      );
      Map<String, dynamic>? sent;
      final client = VelumClient.android(
        directory: folder,
        request: (method, body) async {
          if (method == 'connect') sent = body;
          return {'state': 'disconnected'};
        },
      );
      addTearDown(() async {
        client.dispose();
        await folder.delete(recursive: true);
      });
      final old = [
        rule('cidr', 'invalid network'),
        rule('domain', 'https://example.org'),
      ];
      await File('${folder.path}/profiles.json').writeAsString(
        jsonEncode({
          'version': 2,
          'profiles': [
            {'uri': 'trojan://fake@192.0.2.1:443'},
          ],
          'settings': {'routeMode': 'rules', 'rules': old},
        }),
      );
      await client.initialize();
      expect(client.profiles, hasLength(1));
      expect(client.settings['routeMode'], 'rules');
      expect(client.settings['rules'], old);
      await client.reconnect();
      expect(sent, isNull);
      await expectLater(
        client.restoreBackup(client.exportBackup()),
        throwsFormatException,
      );
      await expectLater(
        client.saveSettings({
          'rules': [old.first, old.first],
        }),
        throwsFormatException,
      );
      await client.saveSettings({'theme': 'dark'});
      await client.saveSettings({
        'rules': [old.first],
      });
      await client.reconnect();
      expect(sent, isNull);
      final valid = [rule('cidr', '10.0.0.0/8')];
      await client.saveSettings({'rules': valid});
      await client.reconnect();
      expect(sent!['settings']['rules'], valid);
      await client.saveSettings({'routeMode': 'global'});
      await client.reconnect();
      expect(sent!['settings']['rules'], isEmpty);
      expect(client.settings['rules'], valid);
    },
  );
}
