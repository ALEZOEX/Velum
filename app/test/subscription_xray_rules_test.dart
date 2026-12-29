import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_rules.dart';
import 'package:velum/subscription_xray_rules.dart';
import 'package:velum/xray_subscription.dart' show decodeSubscriptionJson;

typedef _Row = Map<String, dynamic>;

_Row _record({bool auto = false}) {
  final proxy = auto ? {'balancerTag': 'load'} : {'outboundTag': 'proxy'};
  return {
    'remarks': 'private-name',
    'dns': {
      'servers': ['private-dns.invalid'],
    },
    'observatory': {'probeURL': 'https://private-url.invalid'},
    'outbounds': <_Row>[
      if (auto)
        for (var i = 0; i < 193; i++) {'tag': 'node-$i', 'protocol': 'vless'}
      else
        {'tag': 'proxy', 'protocol': 'vless'},
      {'tag': 'direct', 'protocol': 'freedom'},
      {'tag': 'block', 'protocol': 'blackhole'},
    ],
    'routing': <String, dynamic>{
      'domainStrategy': 'AsIs',
      if (auto)
        'balancers': [
          <String, dynamic>{
            'tag': 'load',
            'selector': ['node-'],
            'fallbackTag': 'node-1',
            'strategy': {'type': 'leastPing'},
          },
        ],
      'rules': <_Row>[
        {
          'type': 'field',
          'outboundTag': 'block',
          'domain': ['geosite:category-ads', 'geosite:win-spy'],
        },
        {
          'type': 'field',
          ...proxy,
          'domain': [
            auto ? 'domain:GAME.example.ru' : 'domain:game.example.ru',
          ],
        },
        {
          'type': 'field',
          'outboundTag': 'direct',
          'domain': ['domain:ru', 'domain:su', 'full:localhost'],
        },
        {
          'type': 'field',
          'outboundTag': 'direct',
          'ip': ['192.0.2.0/24', '2001:db8::/32', 'geoip:ru'],
        },
        {'type': 'field', ...proxy, 'network': 'tcp,udp'},
      ],
    },
  };
}

void main() {
  test('StringList and empty leastPing settings preserve ordered shared rules', () {
    final expected = sharedXrayRouting(_record())!.export();
    final balanced = _record(auto: true);
    final routing = balanced['routing'];
    routing['domainStrategy'] = 'asis';
    final group = routing['balancers'].single;
    group['selector'] = 'node-';
    group['strategy'] = {'type': 'leastping', 'settings': <String, dynamic>{}};
    final rules = routing['rules'] as List<_Row>;
    for (final rule in rules) {
      for (final name in ['ip', 'domain']) {
        if (rule[name] case final List values) rule[name] = values.join(',');
      }
    }
    rules[2]['domains'] = rules[2].remove('domain');
    final original = jsonEncode(balanced);
    expect(sharedXrayRouting([balanced, _record()])!.export(), expected);
    expect(jsonEncode(balanced), original);
    group['selector'] =
        'node-0,node-1,node-2,node-3,node-4,node-5,node-6,node-7,node-8,node-9';
    expect(sharedXrayRouting(balanced)!.export(), expected);
  });

  test(
    'never infer or broaden an invalid StringList condition or selector',
    () {
      for (final selector in <Object>[
        'node-,direct',
        'node-,',
        'node-,node-1',
        'node-, node-1',
        ['node-1,node-2'],
        List.filled(501, 'node-'),
      ]) {
        final row = _record(auto: true);
        row['routing']['balancers'].single['selector'] = selector;
        expect(() => sharedXrayRouting(row), throwsFormatException);
      }
      for (final domain in <Object>[
        'domain:ru,',
        ',domain:su',
        'domain:ru,regexp:private',
        ['domain:ru,full:localhost'],
        List.filled(499, 'domain:ru').join(','),
      ]) {
        final row = _record();
        row['routing']['rules'][2]['domain'] = domain;
        expect(() => sharedXrayRouting(row), throwsFormatException);
      }
      final row = _record();
      row['routing']['rules'][2]['domains'] = 'full:private.example';
      expect(() => sharedXrayRouting(row), throwsFormatException);
    },
  );

  test('labels and paired terminal rules preserve the exact common policy', () {
    final expected = sharedXrayRouting(_record())!.export();
    for (final reverse in [false, true]) {
      final manual = _record();
      final balanced = _record(auto: true);
      final tagged = balanced['routing']['rules'] as List<_Row>;
      tagged.first['RULETAG'] = 'private-label';
      final last = tagged.removeLast();
      final pair = [
        {...last, 'network': 'TCP', 'ruleTag': 't'},
        {
          ...last,
          'network': ['udp'],
          'ruleTag': 'u',
        },
      ];
      tagged.addAll(reverse ? pair.reversed : pair);
      final data = [balanced, manual];
      final source = jsonEncode(data);
      expect(sharedXrayRouting(data)!.export(), expected);
      expect(jsonEncode(data), source);
      tagged.first['RULETAG'] = 'u';
      expect(() => sharedXrayRouting(data), throwsFormatException);
    }
  });

  test('a split terminal proxy cannot mask a constraint, direct or a gap', () {
    for (final change in <_Row>[
      {'network': 'udp'},
      {'network': 'tcp, udp'},
      {
        'network': ['tcp,udp'],
      },
      {'ruleTag': 'x', 'RuleTag': 'y'},
      {'ruleTag': 1},
      {'port': '443'},
      {'outboundTag': 'direct'},
      {'balancerTag': 'other'},
      {'type': 'other'},
      {
        'webhook': {'url': 'https://private.invalid'},
      },
    ]) {
      final row = _record();
      final rules = row['routing']['rules'] as List<_Row>;
      final tail = rules.removeLast();
      rules.add({...tail, 'network': 'tcp', ...change});
      rules.add({...tail, 'network': 'udp'});
      expect(() => sharedXrayRouting(row), throwsFormatException);
    }
  });

  test('194 Xray records yield one ordered profile with literal Geo IDs', () {
    final raw = jsonEncode([
      _record(auto: true),
      for (var i = 0; i < 193; i++) _record(),
    ]);
    final data = decodeSubscriptionJson(raw);
    final profile = sharedXrayRouting(data)!;
    expect(jsonEncode(data), raw);
    expect(profile.mode, 'rules');
    expect(profile.export(), isNot(contains('private-')));
    expect(profile.rules.map((r) => (r['action'], r['type'], r['value'])), [
      ('block', 'geosite', 'category-ads'),
      ('block', 'geosite', 'win-spy'),
      ('proxy', 'domain', 'game.example.ru'),
      ('direct', 'domain', 'ru'),
      ('direct', 'domain', 'su'),
      ('direct', 'domainExact', 'localhost'),
      ('direct', 'cidr', '192.0.2.0/24'),
      ('direct', 'cidr', '2001:db8::/32'),
      ('direct', 'geoip', 'ru'),
      ('proxy', 'protocol', 'tcp'),
      ('proxy', 'protocol', 'udp'),
    ]);
    (data as List).last['routing']['rules'][0]['domain'] = ['geosite:other'];
    expect(() => sharedXrayRouting(data), throwsFormatException);
  });

  test('both final transports take precedence over direct exclusions', () {
    final row = _record();
    row['routing']['rules'].removeRange(0, 4);
    final rules = sharedXrayRouting(row)!.rules;
    for (final transport in ['tcp', 'udp']) {
      expect(
        previewRoute(
          rules,
          domain: 'other.example',
          transport: transport,
          exclusions: 'other.example',
        ),
        contains('Через прокси'),
      );
    }
  });

  test('only uniformly absent or empty policies return null', () {
    final absent = _record()..remove('routing');
    final empty = _record()..['routing'] = {'rules': []};
    expect(
      sharedXrayRouting([
        absent,
        empty,
        {'routing': {}},
      ]),
      isNull,
    );
    for (final rows in [
      [absent, _record()],
      [_record(), empty],
      [
        _record(),
        _record()..['routing'] = {'rules': null},
      ],
    ]) {
      expect(() => sharedXrayRouting(rows), throwsFormatException);
    }
  });

  test('reject reordering, changed actions and case collisions', () {
    final row = _record();
    final rules = row['routing']['rules'] as List<_Row>;
    final changed = _record();
    changed['routing']['rules'][2]['outboundTag'] = 'proxy';
    expect(() => sharedXrayRouting([changed, row]), throwsFormatException);
    rules.insert(1, rules.removeAt(2));
    expect(() => sharedXrayRouting([row, _record()]), throwsFormatException);
    row['Routing'] = {};
    expect(() => sharedXrayRouting(row), throwsFormatException);
  });

  test('never trust outbound tag names without a unique protocol', () {
    for (final i in [0, 1, 2]) {
      final row = _record();
      final out = row['outbounds'] as List<_Row>;
      final original = out[i];
      out[i] = {...original, 'protocol': i == 0 ? 'freedom' : 'vless'};
      expect(() => sharedXrayRouting(row), throwsFormatException);
      out.removeAt(i);
      expect(() => sharedXrayRouting(row), throwsFormatException);
      out.addAll([original, original]);
      expect(() => sharedXrayRouting(row), throwsFormatException);
    }
  });

  test('reject configured bypasses and multiple independent VLESS targets', () {
    final redirect = _record();
    redirect['outbounds'][1]['settings'] = {'redirect': 'private.invalid:80'};
    expect(() => sharedXrayRouting(redirect), throwsFormatException);
    final ambiguous = _record();
    ambiguous['outbounds'].add(<String, dynamic>{
      'tag': 'another',
      'protocol': 'vless',
    });
    expect(() => sharedXrayRouting(ambiguous), throwsFormatException);
  });

  test('a balancer cannot include, fall back to or hide a non-proxy', () {
    for (final change in <_Row>[
      {
        'selector': ['missing'],
      },
      {
        'selector': ['Node-'],
      },
      {
        'selector': ['node-', 'direct'],
      },
      {
        'selector': [''],
      },
      {'fallbackTag': 'direct'},
      {'fallbackTag': 'missing'},
      {'tag': 'other'},
      {
        'strategy': {'type': 'custom'},
      },
      {
        'strategy': {
          'type': 'leastPing',
          'settings': {'unknown': true},
        },
      },
      {
        'Selector': ['block'],
      },
      {'unknown': true},
    ]) {
      final row = _record(auto: true);
      row['routing']['balancers'].single.addAll(change);
      expect(() => sharedXrayRouting(row), throwsFormatException);
    }
    final row = _record(auto: true);
    row['outbounds'][192]['protocol'] = 'freedom';
    expect(() => sharedXrayRouting(row), throwsFormatException);
    final multiple = _record(auto: true);
    final groups = multiple['routing']['balancers'] as List;
    groups.add(groups.single);
    expect(() => sharedXrayRouting(multiple), throwsFormatException);
  });

  test('invalid conditions fail the whole proposal with a safe message', () {
    for (final change in <_Row>[
      {'type': 'other'},
      {
        'domain': ['domain:.example.ru'],
      },
      {
        'domain': ['domain:com'],
      },
      {
        'domain': ['domain:private.example', 'regexp:private'],
      },
      {
        'domain': ['private.example'],
      },
      {
        'domain': ['geosite:private@extra'],
      },
      {
        'domain': ['geoip:ru'],
      },
      {
        'domain': ['full: localhost'],
      },
      {'domain': []},
      {
        'domain': [1],
      },
      {'domain': null},
      {
        'Domain': ['domain:private.example'],
      },
      {
        'ip': ['192.0.2.1'],
      },
      {'balancerTag': 'hidden'},
      {'port': '443'},
      {'outboundTag': 'private'},
    ]) {
      final row = _record();
      row['routing']['rules'][1].addAll(change);
      expect(
        () => sharedXrayRouting(row),
        throwsA(
          isA<FormatException>().having(
            (e) => e.toString(),
            'message',
            isNot(contains('private')),
          ),
        ),
      );
    }
    for (final ip in ['0.0.0.0/33', 'geoip:!ru', 'geosite:ru', 'ext:file:ru']) {
      final row = _record();
      row['routing']['rules'][3]['ip'] = [ip];
      expect(() => sharedXrayRouting(row), throwsFormatException);
    }
  });

  test('reject unsupported strategy and missing or partial terminal rule', () {
    for (final change in <_Row>[
      {'domainStrategy': 'IPIfNonMatch'},
      {'rules': null},
      {'unknown': true},
      {'balancers': null},
    ]) {
      final row = _record();
      row['routing'].addAll(change);
      expect(() => sharedXrayRouting(row), throwsFormatException);
    }
    final row = _record();
    final rules = row['routing']['rules'] as List<_Row>;
    rules.last['network'] = 'tcp';
    expect(() => sharedXrayRouting(row), throwsFormatException);
    rules.last['network'] = 'tcp,udp';
    rules.last['outboundTag'] = 'direct';
    expect(() => sharedXrayRouting(row), throwsFormatException);
    rules.removeLast();
    expect(() => sharedXrayRouting(row), throwsFormatException);
  });

  test(
    '500 limit includes expansions, duplicate values and both transports',
    () {
      final row = _record();
      final rules = row['routing']['rules'] as List<_Row>;
      rules.removeRange(1, 4);
      final values = List.filled(498, 'domain:x.example', growable: true);
      rules.first['domain'] = values;
      expect(sharedXrayRouting(row)!.rules, hasLength(500));
      values.add('domain:y.example');
      expect(() => sharedXrayRouting(row), throwsFormatException);
    },
  );
}
