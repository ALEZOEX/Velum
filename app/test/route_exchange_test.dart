import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

import 'happ_clipboard_fixture.dart';
import 'incy_clipboard_fixture.dart';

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
  test('Happ clipboard settings can only be omitted after manual review', () {
    final link = happClipboardLink();
    for (final android in [false, true]) {
      expect(
        () => importRouting(link, android: android),
        throwsFormatException,
      );
      final preview = previewRoutingImport(link, android: android);
      expect(preview.review, RoutingReview.happ);
      final rules = [
        _rule('block', 'domain', 'block.example.org'),
        _rule('proxy', 'domain', 'proxy.example.org'),
        _rule('direct', 'ip', '198.51.100.10'),
      ];
      expect(
        preview.profile.toJson(),
        RouteProfile('VelumLab', 'rules', rules).toJson(),
      );
      final copy = exportHapp(preview.profile);
      expect(_payload(copy)['DnsHosts'], isEmpty);
      expect(jsonEncode(_payload(copy)), isNot(contains('.invalid')));
      expect(previewRoutingImport(copy, android: android).review, isNull);
      expect(importRouting(copy, android: android).rules, rules);
    }
  });

  test('Manual review cannot hide incompatible rules or unknown fields', () {
    final original = happClipboardLink();
    final json = jsonEncode(happClipboardFixture);
    for (final input in [
      original.replaceFirst('/add/', '/onadd/'),
      original.replaceFirst('happ:', 'incy:'),
      json,
      _link('happ', json.replaceFirst('{', '{"Geoipurl":"",')),
      _link(
        'happ',
        json.replaceFirst(
          '"DnsHosts":{',
          '"DnsHosts":{"remote.invalid":"192.0.2.1",',
        ),
      ),
      for (final key in happClipboardFixture.keys)
        _link('happ', jsonEncode({...happClipboardFixture}..remove(key))),
      for (final change in <Map<String, Object?>>[
        {'GlobalProxy': 'false'},
        {'DomainStrategy': 'IPIfNonMatch'},
        {'FakeDNS': 'true'},
        {'RouteOrder': 'direct-direct-proxy'},
        {'Unknown': true},
        {'RemoteDns': 'custom'},
        {'UseChunkFiles': true},
        {'LastUpdated': -1},
        {'LastUpdated': 1700000000000},
        {'LastUpdated': 1700000000.0},
        {'LastUpdated': null},
        {'Geoipurl': 'file:///path'},
        {'Geositeurl': 'https://user@assets.invalid/geosite.dat'},
        {'DomesticDNSType': 'DoU'},
        {'RemoteDNSIP': '192.0.2.2'},
        {'RemoteDNSDomain': 'http://remote.invalid/dns-query'},
        {
          'DnsHosts': {'remote.invalid': '192.0.2.1', 'domestic.invalid': {}},
        },
        {
          'DirectIp': ['geoip:private'],
        },
        {
          'ProxySites': ['geosite:category'],
        },
        {
          'DirectSites': ['regexp:.*'],
        },
        {'BlockIp': List.filled(501, '192.0.2.1')},
      ])
        happClipboardLink(change),
    ]) {
      expect(
        () => previewRoutingImport(input, android: false),
        throwsFormatException,
      );
    }
  });

  test('One inert routing header round-trips both export formats', () {
    final ips = RouteProfile('Тест', 'rules', [
      _rule('block', 'cidr', '192.0.2.0/24'),
      _rule('direct', 'ip', '198.51.100.10'),
    ]);
    final happ = RouteProfile('Тест доменов', 'rules', [
      _rule('block', 'domain', 'private.example.org'),
      _rule('direct', 'domain', 'example.org'),
    ]);
    for (final (source, link, header) in [
      (happ, exportHapp(happ), exportHapp(happ, header: true)),
      (ips, exportIncy(ips), exportIncy(ips, header: true)),
    ]) {
      expect(header, 'routing: $link');
      expect(header, isNot(contains('onadd')));
      final encoded = link.split('/add/').last;
      for (final input in [
        header,
        'ROUTING:\t$encoded',
        'Routing:${link.replaceFirst('/add/', '/onadd/')}',
      ]) {
        expect(_read(input).toJson(), source.toJson());
      }
    }
  });

  test('Only explicit INCY links have the documented AsIs default', () {
    final data = _empty()
      ..remove('DomainStrategy')
      ..['BlockIp'] = ['192.0.2.8'];
    final json = jsonEncode(data);
    final encoded = base64.encode(utf8.encode(json));
    for (final scheme in ['incy', '']) {
      for (final method in ['add', 'onadd']) {
        final link = _link(scheme, json, method: method);
        for (final input in [link, 'routing: $link']) {
          final profile = _read(input);
          expect(profile.rules, [_rule('block', 'ip', '192.0.2.8')]);
          expect(
            previewRoute(profile.rules, ip: '192.168.1.1'),
            contains('Через прокси'),
          );
          expect(_payload(exportIncy(profile))['DomainStrategy'], 'AsIs');
        }
      }
    }
    for (final input in [
      json,
      encoded,
      'routing: $encoded',
      _link('happ', json),
      _link('', jsonEncode({...data, 'RouteOrder': 'block-direct-proxy'})),
      _link('incy', jsonEncode({...data, 'DomainStrategy': null})),
      _link('incy', jsonEncode({...data, 'GlobalProxy': 'false'})),
      _link('incy', jsonEncode({...data}..remove('DirectIp'))),
    ]) {
      expect(() => _read(input), throwsFormatException);
    }
  });

  test('Empty DNS placeholders and geofile metadata stay inert', () {
    for (final scheme in ['happ', 'incy']) {
      final data = {
        ..._empty(),
        'RemoteDNSType': '',
        'RemoteDNSDomain': '',
        'RemoteDNSIP': '',
        'DomesticDNSType': '',
        'DomesticDNSDomain': '',
        'DomesticDNSIP': '',
        'LastUpdated': '1693826255',
        'UseChunkFiles': true,
        'ProxyIp': ['192.0.2.1'],
      };
      final profile = _read(_link(scheme, jsonEncode(data)));
      expect(profile.rules, [_rule('proxy', 'ip', '192.0.2.1')]);
      final result = _payload(
        scheme == 'happ' ? exportHapp(profile) : exportIncy(profile),
      );
      for (final key in [
        'UseChunkFiles',
        'LastUpdated',
        'DomesticDNSIP',
        'RemoteDNSType',
      ]) {
        expect(result.containsKey(key), isFalse);
      }
      for (final change in [
        {'UseChunkFiles': 'yes'},
        {'UseChunkFiles': 1},
        {'LastUpdated': '1693826255000'},
        {'LastUpdated': '1e9'},
        {'LastUpdated': 1693826255},
        {'LastUpdated': null},
        {'RemoteDNSDomain': 'https://private.invalid/key'},
        {'RemoteDNSType': 'DoH'},
        {'DomesticDNSType': 'DoU'},
        {'DomesticDNSIP': '192.0.2.2'},
        {'Geositeurl': 'https://private.invalid/key'},
      ]) {
        final link = _link(scheme, jsonEncode({...data, ...change}));
        expect(() => _read('routing: $link'), throwsFormatException);
      }
    }
  });

  test('Rejects multiple headers, URLs and activation commands as data', () {
    final json = jsonEncode(_empty());
    final link = _link('incy', json);
    final duplicate = json.replaceFirst('{', '{"GlobalProxy":"false",');
    final large = jsonEncode({
      ..._empty(),
      'BlockIp': List.filled(501, '192.0.2.1'),
    });
    for (final input in [
      'routing:',
      'routing: off',
      'routing: ://routing/off',
      'routing: $json',
      'routing: $link\r\nAuthorization: private',
      'routing: $link\nrouting: $link',
      'routing: routing: $link',
      'routing: https://private.invalid/key',
      'routing: ${_link('unknown', json)}',
      'routing: ${_link('happ', duplicate)}',
      'routing: ${_link('incy', large)}',
    ]) {
      expect(() => _read(input), throwsFormatException);
    }
  });

  test('Refusals identify the incompatible setting without its value', () {
    const secret = 'private.invalid';
    for (final (changed, error) in [
      ({'GlobalProxy': secret}, 'GlobalProxy'),
      ({'DomainStrategy': secret}, 'DomainStrategy'),
      ({'LastUpdated': secret}, 'LastUpdated'),
      ({'RemoteDNSIP': secret}, 'DNS'),
      ({'Geoipurl': 'https://$secret/key'}, 'геобаз'),
      (
        {
          'BlockSites': ['geosite:$secret'],
        },
        'геокатегорий',
      ),
    ]) {
      final raw = jsonEncode({..._empty(), ...changed});
      expect(
        () => _read('routing: ${_link('happ', raw)}'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains(error), isNot(contains(secret))),
          ),
        ),
      );
    }
  });

  test('Unordered suffix conflicts are rejected in both directions', () {
    final compatible = _read(
      _link(
        'happ',
        jsonEncode({
          ..._empty(),
          'DirectSites': ['domain:cdn.example.org', 'domain:example.org'],
          'BlockSites': ['domain:notexample.org'],
        }),
      ),
    );
    expect(compatible.rules.length, 3);
    for (final (direct, blocked) in [
      ('cdn.example.org', 'example.org'),
      ('example.org', 'cdn.example.org'),
    ]) {
      final data = {
        ..._empty(),
        'DirectSites': ['domain:$direct'],
        'BlockSites': ['domain:$blocked'],
      };
      expect(
        () => _read(_link('happ', jsonEncode(data))),
        throwsFormatException,
      );
      final ordered = _read(
        _link(
          'happ',
          jsonEncode({...data, 'RouteOrder': 'block-direct-proxy'}),
        ),
      );
      expect(
        previewRoute(ordered.rules, domain: 'cdn.example.org'),
        contains('№1'),
      );
      expect(ordered.rules.first['action'], 'block');
    }
  });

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

  test('INCY links disable both bypasses and accept only the false pair', () {
    final link = exportIncy(const RouteProfile('Lab', 'rules', []));
    final data = _payload(link);
    expect(data, {
      ..._empty(),
      'Name': 'Lab',
      'FakeDNS': 'false',
      'DnsHosts': {},
      'bypassPrivateIPs': false,
      'bypassLocalDNS': false,
    });
    expect(_read(jsonEncode(data)).rules, isEmpty);
    expect(() => _read(_link('happ', jsonEncode(data))), throwsFormatException);
    for (final key in ['bypassPrivateIPs', 'bypassLocalDNS']) {
      for (final changed in [
        {...data}..remove(key),
        for (final bad in [true, 'false', 0, null]) {...data, key: bad},
      ]) {
        final raw = _link('incy', jsonEncode(changed));
        expect(
          () => previewRoutingImport(raw, android: false),
          throwsFormatException,
        );
      }
    }
  });

  test(
    'INCY JSON requires manual review and copies only explicit IP rules',
    () {
      for (final bypass in [false, true]) {
        final json = jsonEncode({
          ...incyClipboardFixture,
          'bypassPrivateIPs': bypass,
        });
        expect(() => _read(json), throwsFormatException);
        for (final android in [true, false]) {
          final preview = previewRoutingImport(json, android: android);
          expect(
            preview.review,
            bypass ? RoutingReview.incyWithPrivateBypass : RoutingReview.incy,
          );
          final expected = RouteProfile('Lab', 'rules', [
            _rule('block', 'cidr', '192.0.2.0/24'),
            _rule('proxy', 'ip', '203.0.113.8'),
            _rule('direct', 'ip', '198.51.100.10'),
          ]);
          expect(preview.profile.toJson(), expected.toJson());
          expect(
            previewRoute(preview.profile.rules, ip: '10.0.0.1'),
            contains('Через прокси'),
          );
          expect(exportIncy(preview.profile), exportIncy(expected));
        }
      }
    },
  );

  test('INCY bypass rejects conflicts including covering CIDRs', () {
    for (final key in ['BlockIp', 'ProxyIp']) {
      for (final ip in [
        '10.0.0.1',
        '172.16.0.0/12',
        '192.168.9.0/24',
        '8.0.0.0/6',
        '127.0.0.1',
      ]) {
        final data = {
          ...incyClipboardFixture,
          key: [ip],
        };
        expect(
          () => previewRoutingImport(jsonEncode(data), android: true),
          throwsFormatException,
        );
        data['bypassPrivateIPs'] = false;
        expect(
          previewRoutingImport(jsonEncode(data), android: true).review,
          RoutingReview.incy,
        );
      }
    }
  });

  test('INCY private bypass respects CGNAT and link-local boundaries', () {
    for (final (before, first, last, after) in [
      ('100.63.255.255', '100.64.0.0', '100.127.255.255', '100.128.0.0'),
      ('169.253.255.255', '169.254.0.0', '169.254.255.255', '169.255.0.0'),
    ]) {
      String legacy(String proxy, String block) => _link(
        'incy',
        jsonEncode({
          ..._empty(),
          'ProxyIp': [proxy],
          'BlockIp': [block],
        }),
      );

      expect(_read(legacy(before, after)).rules, [
        _rule('block', 'ip', after),
        _rule('proxy', 'ip', before),
      ]);
      expect(() => _read(legacy(first, after)), throwsFormatException);
      expect(() => _read(legacy(before, last)), throwsFormatException);

      final profile = RouteProfile('Lab', 'rules', [
        _rule('proxy', 'ip', first),
        _rule('block', 'ip', last),
      ]);
      final copy = _read(exportIncy(profile));
      expect(copy.rules, profile.rules);
      expect(
        previewRoute(copy.rules, ip: first),
        endsWith(routeActions['proxy']!),
      );
      expect(
        previewRoute(copy.rules, ip: last),
        endsWith(routeActions['block']!),
      );
    }
  });

  test('Legacy INCY links reject ambiguous private bypass priorities', () {
    for (final field in ['BlockIp', 'ProxyIp']) {
      for (final address in ['10.0.0.1', '192.168.9.0/24', '8.0.0.0/6']) {
        final data = {
          ..._empty(),
          field: [address],
        };
        final clipboard = jsonEncode({
          ...incyClipboardFixture,
          field: [address],
        });
        expect(
          () => previewRoutingImport(clipboard, android: false),
          throwsFormatException,
        );
        for (final scheme in ['incy', '']) {
          for (final method in ['add', 'onadd']) {
            final link = _link(scheme, jsonEncode(data), method: method);
            for (final input in [link, 'routing: $link']) {
              expect(() => _read(input), throwsFormatException);
              expect(
                () => previewRoutingImport(input, android: false),
                throwsFormatException,
              );
            }
          }
        }
        final explicit = jsonEncode({
          ...data,
          'bypassPrivateIPs': false,
          'bypassLocalDNS': false,
        });
        final rule = _read(_link('incy', explicit)).rules.single;
        expect(rule['value'], address);
        expect(rule['action'], field == 'BlockIp' ? 'block' : 'proxy');
        expect(_read(_link('happ', jsonEncode(data))).rules, [rule]);
      }
    }
    final compatible = _link(
      'incy',
      jsonEncode({
        ..._empty(),
        'DirectIp': ['10.0.0.1'],
        'BlockIp': ['192.0.2.1'],
      }),
    );
    expect(_read(compatible).rules, [
      _rule('direct', 'ip', '10.0.0.1'),
      _rule('block', 'ip', '192.0.2.1'),
    ]);
  });

  test('Stripping an INCY link cannot hide private bypass conflicts', () {
    List<String> envelopes(Map<String, dynamic> data) {
      final json = jsonEncode(data);
      final token = base64.encode(utf8.encode(json));
      return [json, token, 'routing: $token'];
    }

    for (final (field, rule) in [
      ('BlockIp', _rule('block', 'ip', '10.0.0.1')),
      ('ProxyIp', _rule('proxy', 'cidr', '8.0.0.0/6')),
    ]) {
      final data = {
        ..._empty(),
        field: [rule['value']!],
      };
      for (final input in envelopes(data)) {
        expect(() => _read(input), throwsFormatException);
        expect(
          () => previewRoutingImport(input, android: false),
          throwsFormatException,
        );
      }
      for (final input in [
        ...envelopes({
          ...data,
          'bypassPrivateIPs': false,
          'bypassLocalDNS': false,
        }),
        ...envelopes({...data, 'RouteOrder': 'block-direct-proxy'}),
      ]) {
        expect(_read(input).rules, [rule]);
      }
    }
    for (final input in envelopes({
      ..._empty(),
      'DirectIp': ['10.0.0.1'],
      'BlockIp': ['192.0.2.1'],
    })) {
      expect(_read(input).rules, [
        _rule('direct', 'ip', '10.0.0.1'),
        _rule('block', 'ip', '192.0.2.1'),
      ]);
    }
  });

  test('INCY review rejects inconsistent DoH endpoints', () {
    for (final android in [false, true]) {
      for (final remote in [
        'https://remote.invalid/different-path',
        'https://remote.invalid:8443/dns-query',
        'https://198.51.100.10/dns-query',
      ]) {
        final raw = jsonEncode({
          ...incyClipboardFixture,
          'RemoteDNSDomain': remote,
        });
        expect(
          () => previewRoutingImport(raw, android: android),
          throwsFormatException,
          reason: remote,
        );
      }
    }
  });

  test('INCY review requires the complete local JSON shape', () {
    final json = jsonEncode(incyClipboardFixture);
    for (final input in [
      _link('incy', json),
      _link('happ', json),
      base64.encode(utf8.encode(json)),
      json.replaceFirst('{', '{"id":"duplicate",'),
      for (final key in incyClipboardFixture.keys)
        jsonEncode({...incyClipboardFixture}..remove(key)),
      for (final change in <Map<String, Object?>>[
        {'Unknown': null},
        {'type': 'OTHER'},
        {'GlobalProxy': false},
        {'FakeDNS': true},
        {'DomainStrategy': 'IPIfNonMatch'},
        {'RouteOrder': 'direct-proxy-block'},
        {'bypassPrivateIPs': 'false'},
        {'bypassLocalDNS': true},
        {'sourceURL': 'https://feed.invalid'},
        {'providerSubscriptionId': 'id'},
        {'providerName': 'name'},
        {'updateInterval': 1},
        {'id': 'bad'},
        {'Geoipurl': 'file:///path'},
        {'RemoteDNSDomain': 'http://dns.invalid/query'},
        {
          'remoteDnsAddresses': {'host': '192.0.2.1'},
        },
        {'DnsHosts': []},
        {
          'BlockSites': ['domain:example.org'],
        },
        {
          'ProxyIp': ['geoip:private'],
        },
        {
          'DirectIp': ['192.0.2.1'],
        },
        {
          'ProxyIp': ['2001:db8::1'],
        },
        {'BlockIp': List.filled(501, '192.0.2.1')},
      ])
        jsonEncode({...incyClipboardFixture, ...change}),
    ]) {
      expect(
        () => previewRoutingImport(input, android: false),
        throwsFormatException,
      );
    }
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

  test('Happ full: round-trip preserves exact match and group order', () {
    final input = _link(
      'happ',
      jsonEncode({
        ..._empty(),
        'RouteOrder': 'proxy-direct-block',
        'ProxySites': ['full:Login.example.org'],
        'DirectSites': ['domain:example.org', 'full:other.test'],
      }),
    );
    final imported = importRouting(input, android: true);
    expect(
      imported.rules.first,
      _rule('proxy', 'domainExact', 'login.example.org'),
    );
    expect(
      previewRoute(imported.rules, domain: 'login.example.org'),
      contains('Через прокси'),
    );
    expect(
      previewRoute(imported.rules, domain: 'child.login.example.org'),
      contains('Напрямую'),
    );
    expect(
      previewRoute(imported.rules, domain: 'child.other.test'),
      contains('Через прокси'),
    );
    final link = exportHapp(imported, header: true);
    expect(_payload(link)['ProxySites'], ['full:login.example.org']);
    expect(_payload(link)['DirectSites'], [
      'domain:example.org',
      'full:other.test',
    ]);
    expect(importRouting(link, android: false).rules, imported.rules);
    expect(() => exportIncy(imported), throwsFormatException);
    expect(
      () => importRouting(
        _link(
          'incy',
          jsonEncode({
            ..._empty(),
            'DirectSites': ['full:example.org'],
          }),
        ),
        android: false,
      ),
      throwsFormatException,
    );
    expect(
      () => importRouting(
        _link(
          'happ',
          jsonEncode({
            ..._empty(),
            'ProxySites': ['full:example.org'],
            'DirectSites': ['domain:example.org'],
          }),
        ),
        android: false,
      ),
      throwsFormatException,
    );
  });

  test(
    'Only explicit literal domain selectors and unambiguous addresses transfer',
    () {
      for (final value in [
        'example.org',
        'domain:.example.org',
        'domain:*.example.org',
        'domain: test.invalid',
        'domain:пример.рф',
        'full:',
        'full:.example.org',
        'full:example.org.',
        'full:*.example.org',
        'full:https://example.org',
        'full: example.org',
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
