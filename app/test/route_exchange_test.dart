import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

RouteRule _rule(String action, String type, String value) => {
  'action': action,
  'type': type,
  'value': value,
};

Map<String, dynamic> _empty() => {
  'Name': 'Маршруты 1',
  'GlobalProxy': 'true',
  'DomainStrategy': 'AsIs',
  'DirectSites': [],
  'DirectIp': [],
  'BlockSites': [],
  'BlockIp': [],
  'ProxySites': [],
  'ProxyIp': [],
};

String _link(String scheme, String json, {String method = 'add'}) =>
    '$scheme://routing/$method/${base64.encode(utf8.encode(json))}';

Map<String, dynamic> _payload(String link) {
  final token = link.split('/add/').last;
  return jsonDecode(utf8.decode(base64.decode(base64.normalize(token))))
      as Map<String, dynamic>;
}

RouteProfile _read(String text) => importRouting(text, android: true);

void main() {
  test('Velum native and legacy imports respect platform and catalog', () {
    final native = RouteProfile('Мой профиль', 'rules', [
      _rule('block', 'geoip', 'ru'),
      _rule('direct', 'cidr', '2001:db8::/32'),
      _rule('proxy', 'process', 'browser'),
    ]);
    const catalog = {
      'geoip': {'ru'},
    };
    expect(
      importRouting(native.export(), android: false, catalog: catalog).toJson(),
      native.toJson(),
    );
    expect(
      () => importRouting(native.export(), android: false),
      throwsFormatException,
    );
    expect(
      () => importRouting(native.export(), android: true, catalog: catalog),
      throwsFormatException,
    );
    expect(
      _read('{"format":"velum-routing","routeMode":"global","rules":[]}').name,
      'Импортированный',
    );
  });

  test(
    'Legacy placeholders and explicitly empty direct lists add no bypass',
    () {
      final raw = jsonEncode({
        ..._empty(),
        'RemoteDns': '',
        'DomesticDns': '',
        'Geositeurl': '',
        'Geoipurl': '',
        'DnsHosts': {},
        'LastUpdated': '',
      });
      final profile = _read(_link('happ', raw));
      expect(profile.rules, isEmpty);
      expect(
        previewRoute(profile.rules, ip: '192.168.1.1'),
        contains('Через прокси'),
      );
      final direct = _read(
        _link(
          'happ',
          jsonEncode({
            ..._empty(),
            'GlobalProxy': true,
            'FakeDNS': false,
            'DirectSites': ['domain:example.org'],
            'DirectIp': ['198.51.100.0/24'],
          }),
        ),
      );
      expect(direct.rules, [
        _rule('direct', 'domain', 'example.org'),
        _rule('direct', 'cidr', '198.51.100.0/24'),
      ]);
    },
  );

  test(
    'Happ priority beats JSON field order, preserving sites and IP lists',
    () {
      final json = jsonEncode({
        ..._empty(),
        'DirectSites': ['domain:example.org'],
        'DirectIp': ['192.0.2.0/24'],
        'BlockIp': ['192.0.2.18'],
        'ProxySites': ['domain:safe.example.org'],
        'RouteOrder': 'block-proxy-direct',
        'FakeDNS': 'false',
        'DnsHosts': {},
      });
      final expected = [
        _rule('block', 'ip', '192.0.2.18'),
        _rule('proxy', 'domain', 'safe.example.org'),
        _rule('direct', 'domain', 'example.org'),
        _rule('direct', 'cidr', '192.0.2.0/24'),
      ];
      for (final input in [
        json,
        base64.encode(utf8.encode(json)),
        _link('happ', json),
        _link('happ', json, method: 'onadd'),
      ]) {
        final profile = _read(input);
        expect(profile.mode, 'rules');
        expect(profile.rules, expected);
        expect(
          previewRoute(
            profile.rules,
            ip: '192.0.2.18',
            domain: 'safe.example.org',
          ),
          contains('№1'),
        );
        expect(
          previewRoute(
            profile.rules,
            ip: '192.0.2.19',
            domain: 'x.safe.example.org',
          ),
          contains('№2'),
        );
        expect(
          previewRoute(
            profile.rules,
            ip: '192.0.2.19',
            domain: 'x.example.org',
          ),
          contains('№3'),
        );
        expect(
          previewRoute(
            profile.rules,
            ip: '192.0.2.19',
            domain: 'notexample.org',
          ),
          contains('№4'),
        );
        expect(
          previewRoute(
            profile.rules,
            ip: '198.51.100.1',
            domain: 'notexample.org',
          ),
          contains('Через прокси'),
        );
      }
    },
  );

  test('Happ emits all six complete action orders, including explicit empty arrays', () {
    for (final order in [
      'block-proxy-direct',
      'block-direct-proxy',
      'proxy-block-direct',
      'proxy-direct-block',
      'direct-block-proxy',
      'direct-proxy-block',
    ]) {
      final source = RouteProfile('Порядок', 'rules', [
        for (final action in order.split('-')) ...[
          _rule(action, 'domain', '$action.example.org'),
          _rule(action, 'ip', '198.51.100.10'),
        ],
      ]);
      final link = exportHapp(source);
      expect(link, matches(RegExp(r'^happ://routing/add/[A-Za-z0-9_-]+$')));
      expect(_payload(link)['RouteOrder'], order);
      expect(_payload(link)['GlobalProxy'], 'true');
      expect(_read(link).toJson(), source.toJson());
    }
    final payload = _payload(
      exportHapp(const RouteProfile('Без правил', 'rules', [])),
    );
    for (final key in _empty().keys.where(
      (k) => k.endsWith('Sites') || k.endsWith('Ip'),
    )) {
      expect(payload[key], isEmpty);
    }
    expect(payload.keys, isNot(contains('RemoteDNSIP')));
  });

  test('INCY round-trips disjoint IP rules and refuses ambiguous priority', () {
    final source = RouteProfile('Сети', 'rules', [
      _rule('proxy', 'ip', '192.0.2.1'),
      _rule('direct', 'cidr', '198.51.100.0/24'),
      _rule('block', 'cidr', '203.0.113.0/24'),
    ]);
    final link = exportIncy(source);
    expect(link, startsWith('incy://routing/add/'));
    expect(_payload(link).containsKey('RouteOrder'), isFalse);
    expect(_read(link).toJson(), source.toJson());
    expect(
      _read(link.replaceFirst('/add/', '/onadd/')).toJson(),
      source.toJson(),
    );
    for (final rows in [
      [
        _rule('block', 'ip', '192.0.2.2'),
        _rule('direct', 'cidr', '192.0.2.0/24'),
      ],
      [
        _rule('direct', 'cidr', '192.0.2.0/24'),
        _rule('block', 'ip', '192.0.2.2'),
      ],
      [
        _rule('block', 'cidr', '2001:db8::/32'),
        _rule('proxy', 'ip', '2001:db8::1'),
      ],
      [_rule('direct', 'domain', 'example.org')],
    ]) {
      expect(
        () => exportIncy(RouteProfile('Сети', 'rules', rows)),
        throwsFormatException,
      );
    }
    for (final change in [
      {
        'DirectIp': ['192.0.2.2'],
        'BlockIp': ['192.0.2.0/24'],
      },
      {'RouteOrder': 'proxy-direct-block'},
      {
        'ProxySites': ['domain:example.org'],
      },
    ]) {
      expect(
        () => _read(_link('incy', jsonEncode({..._empty(), ...change}))),
        throwsFormatException,
      );
    }
  });

  test(
    'No false direct default, external downloads or unknown DNS settings',
    () {
      for (final field in _empty().keys) {
        expect(
          () => _read(jsonEncode(_empty()..remove(field))),
          throwsFormatException,
        );
      }
      for (final change in [
        {'GlobalProxy': 'false'},
        {'GlobalProxy': false},
        {'GlobalProxy': 1},
        {'FakeDNS': 'true'},
        {'FakeDNS': true},
        {'FakeDNS': null},
        {'RemoteDns': '192.0.2.2'},
        {'DomesticDNSIP': '192.0.2.3'},
        {
          'DnsHosts': {'internal.invalid': '192.0.2.1'},
        },
        {'Geoipurl': 'https://private.invalid/key'},
        {'Geositeurl': 'file:///path'},
        {'DomainStrategy': 'IPIfNonMatch'},
        {'DomainStrategy': 'IPOnDemand'},
        {'OtherSites': []},
        {'DirectIp': null},
        {'ProxySites': 'domain:test.invalid'},
        {'RouteOrder': 'block-block-direct'},
        {'RouteOrder': 'direct-proxy-other'},
        {'RouteOrder': 'block-proxy'},
        {
          'RouteOrder': ['block', 'direct', 'proxy'],
        },
      ]) {
        final link = _link('happ', jsonEncode({..._empty(), ...change}));
        expect(
          () => _read(link),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              isNot(contains('private.invalid')),
            ),
          ),
        );
      }
    },
  );

  test(
    'Only literal domain suffixes and unambiguous addresses are transferable',
    () {
      for (final value in [
        'example.org',
        'domain:.example.org',
        'domain:*.example.org',
        'domain: test.invalid',
        'domain:пример.рф',
        'full:example.org',
        'geosite:steam',
        'regexp:.*',
        'keyword:hello',
        'https://example.org',
      ]) {
        final input = _link(
          'happ',
          jsonEncode({
            ..._empty(),
            'BlockSites': [value],
          }),
        );
        expect(
          () => importRouting(
            input,
            android: true,
            catalog: const {
              'geosite': {'steam'},
            },
          ),
          throwsFormatException,
        );
      }
      for (final value in [
        'geoip:ru',
        '192.0.2.1/24',
        '192.0.2.0/024',
        '::ffff:192.0.2.1',
        '2001:db8::1/32',
        '2001:db8::/32',
        '2001:db8::1',
        '192.0.2.001',
        'fe80::1%lo',
        '192.0.2.1:80',
        1,
      ]) {
        expect(
          () => _read(
            jsonEncode({
              ..._empty(),
              'DirectIp': [value],
            }),
          ),
          throwsFormatException,
        );
      }
    },
  );

  test('Does not reorder groups, change mode or silently drop a rule', () {
    final directIp = _rule('direct', 'ip', '192.0.2.1');
    for (final profile in [
      RouteProfile('Main', 'global', [directIp]),
      RouteProfile('Main', 'rules', [_rule('block', 'cidr', '2001:db8::/32')]),
      RouteProfile('Main', 'rules', [
        directIp,
        _rule('direct', 'domain', 'example.org'),
      ]),
      RouteProfile('Main', 'rules', [
        directIp,
        _rule('proxy', 'ip', '192.0.2.3'),
        directIp,
      ]),
      RouteProfile('Main', 'rules', [_rule('unknown', 'ip', '192.0.2.1')]),
      for (final type in ['geoip', 'geosite', 'process', 'protocol', 'port'])
        RouteProfile('Main', 'rules', [_rule('direct', type, 'test')]),
    ]) {
      expect(() => exportIncy(profile), throwsFormatException);
      expect(() => exportHapp(profile), throwsFormatException);
    }
    expect(
      () => _read(
        _link(
          'happ',
          jsonEncode({
            ..._empty(),
            'DirectSites': ['domain:example.org'],
            'BlockIp': ['192.0.2.1'],
          }),
        ),
      ),
      throwsFormatException,
    );
  });

  test(
    'Rejects duplicate keys at any depth, invalid links, URLs and commands',
    () {
      final json = jsonEncode(_empty());
      final duplicate = json.replaceFirst('{', r'{"Global\u0050roxy":"false",');
      for (final input in [
        duplicate,
        _link('incy', duplicate),
        '{"format":"velum-routing","routeMode":"rules","rules":[{"type":"ip","action":"block","action":"direct","value":"192.0.2.3"}]}',
        'happ://routing/off',
        'incy://autorouting/add/https://private.invalid/',
        'happ://routing/add/https://private.invalid/',
        'incy://routing/onadd/https://private.invalid/',
        _link('unknown', json),
        '${_link('happ', json)}#fragment',
        '${_link('incy', json)}?edit=1',
        _link('happ', const RouteProfile('Main', 'rules', []).export()),
        _link('incy', _link('happ', json)),
        'happ://routing/add/%3D',
        '////',
        '{}',
        '[]',
      ]) {
        expect(() => _read(input), throwsFormatException);
      }
    },
  );

  test('Bounds input in bytes and counts all rule lists together', () {
    expect(() => _read('я' * 524289), throwsFormatException);
    final full = List.filled(500, '192.0.2.1');
    expect(
      _read(jsonEncode({..._empty(), 'DirectIp': full})).rules.length,
      500,
    );
    expect(
      () => _read(
        jsonEncode({
          ..._empty(),
          'DirectIp': full,
          'BlockIp': ['192.0.2.2'],
        }),
      ),
      throwsFormatException,
    );
    expect(
      () => exportHapp(
        RouteProfile(
          'Many',
          'rules',
          List.filled(501, _rule('block', 'ip', '192.0.2.1')),
        ),
      ),
      throwsFormatException,
    );
  });
}
