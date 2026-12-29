import 'package:flutter_test/flutter_test.dart';
import 'package:velum/xray_subscription.dart';

typedef _Json = Map<String, dynamic>;

_Json _node(String? tag, int id) => {
  'tag': ?tag,
  'protocol': 'vless',
  'settings': {
    'address': 'edge.invalid',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'security': 'tls',
    'tlsSettings': {'serverName': 's$id.invalid'},
  },
};

_Json _balancer() => {
  'tag': 'load',
  'strategy': {'type': 'leastPing'},
  'selector': ['auto-', 'auto-1'],
};

_Json _group({
  List<_Json>? nodes,
  List<Object?>? groups,
  List<Object?>? rules,
}) => {
  'routing': {
    'balancers': groups ?? [_balancer()],
    'rules': ?rules,
  },
  'outbounds': nodes ?? [_node('auto-1', 1), _node('other', 2)],
  'observatory': {
    'subjectSelector': ['other'],
    'probeURL': 'https://ignored.invalid/private',
  },
};

void main() {
  test('StringList selectors keep case and never split an array element', () {
    final expected = xraySubscriptionDetails(_group());
    for (final selector in [
      'auto-',
      'other-,auto-',
      ['auto-'],
    ]) {
      final result = xraySubscriptionDetails(
        _group(groups: [_balancer()..['selector'] = selector]),
      );
      expect(result.autoTransports, expected.autoTransports);
      expect(result.links, expected.links);
    }

    for (final selector in <Object>[
      'Auto-',
      'other-, auto-',
      ['other-,auto-'],
    ]) {
      final result = xraySubscriptionDetails(
        _group(groups: [_balancer()..['selector'] = selector]),
      );
      expect(result.autoTransports, isEmpty);
      expect(result.links, hasLength(2));
    }
  });

  test('the original prefix alone determines membership in an Auto group', () {
    final record = _group(
      nodes: [
        _node('auto-1', 1),
        _node('partner-2', 2),
        _node('Partner-2', 3),
        _node('outside', 4),
      ],
    );
    final expected = xraySubscriptionDetails(
      _group(
        nodes: [_node('auto-1', 1), _node('partner-2', 2)],
        groups: [
          _balancer()..['selector'] = ['auto-', 'partner-'],
        ],
      ),
    );
    final balancer =
        ((record['routing'] as Map)['balancers'] as List).single as Map;
    balancer['selector'] = 'auto-,partner-';
    balancer['strategy'] = {
      'type': 'LEASTPING',
      'settings': <String, dynamic>{},
    };
    final result = xraySubscriptionDetails(record);
    expect(expected.autoTransports, hasLength(2));
    expect(result.autoTransports, expected.autoTransports);
    expect(result.links, hasLength(4));
  });

  test('a tagged or split final rule keeps only the provider pool', () {
    const target = {'type': 'field', 'balancerTag': 'load'};
    final tcp = {...target, 'ruleTag': 't', 'network': 'tcp'};
    final udp = {
      ...target,
      'ruleTag': 'u',
      'network': ['UDP'],
    };
    for (final rules in [
      [
        {...target, 'ruleTag': 'default', 'network': 'tcp,udp'},
      ],
      [
        {
          ...target,
          'ruleTag': '',
          'network': ['UDP', 'Tcp'],
        },
      ],
      [tcp, udp],
      [udp, tcp],
    ]) {
      final result = xraySubscriptionMetadata(
        _group(rules: rules)..['remarks'] = 'Группа | Авто',
      );
      expect(result.autoTitle, 'Группа | Авто');
      expect(result.links, hasLength(2));
      final member = result.links.singleWhere(
        (link) => link.contains('s1.invalid'),
      );
      expect(result.autoTransports, {subscriptionTransportDigest(member)});
    }
  });

  test('split Auto does not infer a fallback from conflicting rules', () {
    const tcp = {'type': 'field', 'balancerTag': 'load', 'network': 'tcp'};
    final udp = {...tcp, 'network': 'udp'};
    for (final rules in <List<Object?>>[
      [tcp, tcp],
      [
        tcp,
        {...udp, 'port': '53'},
      ],
      [
        {
          ...tcp,
          'network': ['tcp,udp'],
        },
        udp,
      ],
      [
        tcp,
        {...udp, 'balancerTag': 'other'},
      ],
      [
        tcp,
        {...udp, 'outboundTag': 'other'},
      ],
      [
        tcp,
        {...udp, 'network': 'udp '},
      ],
      [
        tcp,
        {...udp, 'type': 'other'},
      ],
      [
        {...tcp, 'ruleTag': 'dup'},
        {...udp, 'ruleTag': 'dup'},
      ],
      [
        tcp,
        {...udp, 'ruleTag': false},
      ],
      [
        tcp,
        {...udp, 'ruleTag': 'a', 'Ruletag': 'b'},
      ],
      [
        tcp,
        {
          ...udp,
          'webhook': {'url': 'https://ignored.invalid'},
        },
      ],
    ]) {
      final result = xraySubscriptionMetadata(
        _group(rules: rules)..['remarks'] = 'Группа | Авто',
      );
      expect(result.links, hasLength(2));
      expect(result.autoTitle, isEmpty);
      expect(result.autoTransports, isEmpty);
    }
  });

  test('digest removes only the fragment, preserving query bytes', () {
    const uri = 'vless://a@host:443?path=%23&sni=A';
    const digest =
        '03ca94a3f35b40397ffe1951fd8ac3f077a0b61e09546bb6053b42c08f8731e3';
    expect(subscriptionTransportDigest(uri), digest);
    expect(subscriptionTransportDigest('$uri#Название#2'), digest);
    expect(subscriptionTransportDigest('${uri}a'), isNot(digest));
  });

  test('membership follows raw case-sensitive tags and survives aliases', () {
    final group = _group(
      nodes: [
        _node('auto-1', 1),
        _node('auto-11', 1),
        _node('auto-2', 2),
        _node('Auto-3', 3),
        _node(' auto-4', 4),
        _node('x-auto-5', 5),
        {'protocol': 'freedom', 'tag': 'auto-direct'},
      ],
    );
    final aliases = [_node('North', 1), _node('South', 1)];
    for (final feed in [
      [group, ...aliases],
      [...aliases, group],
    ]) {
      final result = xraySubscriptionDetails(feed);
      final legacy = xrayServersFromJson(feed);
      expect(legacy.links, result.links);
      expect(legacy.autoGroups, 1);
      expect(result.autoGroups, 1);
      expect(result.links, hasLength(6));
      expect(result.links.join(), isNot(contains('ignored.invalid')));
      String digest(String name) => subscriptionTransportDigest(
        result.links.singleWhere((link) => Uri.parse(link).fragment == name),
      );
      expect(digest('North'), digest('South'));
      expect(result.autoTransports, {digest('North'), digest('auto-2')});
    }
  });

  test('193 named servers retain 191 distinct selected transports', () {
    final result = xraySubscriptionDetails([
      _group(nodes: [for (var i = 0; i < 193; i++) _node('auto-$i', i % 191)]),
      for (var i = 0; i < 193; i++) _node('region-$i', i % 191),
    ]);
    expect(result.links, hasLength(193));
    expect(result.autoTransports, hasLength(191));
    expect(
      result.autoTransports,
      result.links.map(subscriptionTransportDigest).toSet(),
    );
  });

  test('multiple groups never combine even with no matches in one', () {
    final unused = _balancer()..['selector'] = ['unused'];
    final single = _group();
    final unmatched = _group(groups: [unused]);
    final multiple = _group(groups: [_balancer(), unused]);
    for (final (feed, count) in [
      ([single, single], 2),
      ([multiple], 1),
      ([single, unmatched], 1),
      ([unmatched, single], 1),
    ]) {
      final result = xraySubscriptionDetails(feed);
      expect(result.autoTransports, isEmpty);
      expect(result.links, isNotEmpty);
      expect(result.autoGroups, count);
    }
  });

  test('invalid selector or strategy never expands to all transports', () {
    for (final group in [
      null,
      _balancer()..remove('selector'),
      for (final invalid in [
        [],
        '',
        ',auto-',
        'auto-,',
        [''],
        ['auto-', null],
        ['a\n'],
      ])
        _balancer()..['selector'] = invalid,
      _balancer()..['Tag'] = 'another',
      _balancer()..['Selector'] = ['other'],
      _balancer()..['Strategy'] = {'type': 'leastPing'},
      _balancer()..['strategy'] = {'type': 'random'},
      _balancer()..remove('strategy'),
    ]) {
      final result = xraySubscriptionDetails(_group(groups: [group]));
      expect(result.links, hasLength(2));
      expect(result.autoTransports, isEmpty);
    }
  });

  test(
    'only final unrestricted TCP and UDP rule can authorize the balancer',
    () {
      final rule = {
        'type': 'field',
        'balancerTag': 'load',
        'network': 'tcp,udp',
      };
      final other = {'network': 'tcp,udp', 'outboundTag': 'other'};
      final valid = xraySubscriptionDetails(_group(rules: [rule]));
      expect(valid.autoTransports, {
        subscriptionTransportDigest(valid.links.last),
      });
      for (final rules in [
        [],
        [rule, other],
        [
          {...rule, 'network': 'tcp'},
        ],
        [
          {...rule, 'balancerTag': 'Load'},
        ],
        [
          {...rule, 'port': '443'},
        ],
        [
          {...rule, 'Network': 'tcp,udp'},
        ],
      ]) {
        final result = xraySubscriptionDetails(_group(rules: rules));
        expect(result.links, valid.links);
        expect(result.autoTransports, isEmpty);
      }
    },
  );

  test('ambiguous and missing grouped outbound tags still fail validation', () {
    for (final tag in [null, ' ', 'auto-1', ' auto-1 ']) {
      final group = _group(nodes: [_node('auto-1', 1), _node(tag, 2)]);
      expect(() => xraySubscriptionDetails(group), throwsFormatException);
    }
    final standalone = xraySubscriptionDetails(_node(null, 1));
    expect(standalone.links, hasLength(1));
    expect(standalone.autoTransports, isEmpty);
  });
}
