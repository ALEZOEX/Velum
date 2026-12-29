import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_discovery.dart';
import 'package:velum/xray_subscription.dart' show subscriptionTransportDigest;

const _tuning = {
  'xPaddingBytes': '100-1000',
  'xmux': {'hKeepAlivePeriod': 25, 'hMaxReusableSecs': '3600-7200'},
};

Map<String, dynamic> _node({
  String? tag,
  String? remarks,
  Map<String, Object>? xhttp,
  String sni = 'front.invalid',
}) => {
  'tag': ?tag,
  'remarks': ?remarks,
  'protocol': 'vless',
  'settings': {
    'address': 'edge.invalid',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    if (xhttp == null) ...{
      'network': 'tcp',
      'security': 'reality',
      'realitySettings': {
        'serverName': sni,
        'publicKey': 'A' * 43,
        'fingerprint': 'chrome',
      },
    } else ...{
      'network': 'xhttp',
      'security': 'tls',
      'tlsSettings': {'serverName': sni},
      'xhttpSettings': {'path': '/edge?a=%2F', ...xhttp},
    },
  },
};

void main() {
  test('Auto recognizes inline and wrapped XHTTP options at one endpoint', () {
    final auto = {
      'routing': {
        'balancers': [
          {
            'tag': 'best',
            'selector': ['own-', 'partner-'],
            'strategy': {'type': 'leastPing'},
          },
        ],
        'rules': [
          {'type': 'field', 'network': 'tcp,udp', 'balancerTag': 'best'},
        ],
      },
      'outbounds': [
        _node(tag: 'own-1'),
        _node(tag: 'partner-1', xhttp: _tuning),
      ],
    };
    final named = [
      _node(remarks: 'North'),
      _node(remarks: 'South', xhttp: {'extra': _tuning}),
      _node(remarks: 'East', xhttp: _tuning, sni: 'other.invalid'),
    ];
    final ids = <String>{};
    for (final provider in ['alpha', 'beta']) {
      final result = parseSubscription(
        jsonEncode([auto, ...named]),
        subscriptionId: provider,
        fullXray: true,
      );
      expect(result.profiles.map((p) => p.name), ['North', 'South', 'East']);
      expect(result.profiles.last.sni, 'other.invalid');
      expect(result.profiles.every((p) => ids.add(p.id)), isTrue);
      expect(result.autoTransports, {
        for (final p in result.profiles.take(2))
          subscriptionTransportDigest(p.uri),
      });
      final query = Uri.parse(result.profiles.last.uri).queryParameters;
      expect(query['xPaddingBytes'], '100-1000');
      expect(query['xmuxHKeepAlivePeriod'], '25');
      expect(query['xmuxHMaxReusableSecs'], '3600-7200');
      expect(query['path'], '/edge?a=%2F');
    }
  });

  test('Auto with own and partner prefixes shares the standalone policy', () {
    final own = _node(tag: 'proxy');
    final partner = _node(tag: 'proxy', sni: 'other.invalid', xhttp: _tuning);
    final group = <String, dynamic>{
      'tag': 'best',
      'selector': ['own-', 'partner-'],
      'strategy': {'type': 'leastPing'},
      'fallbackTag': 'partner-1',
    };
    Map<String, dynamic> row(
      String name,
      List<Map<String, dynamic>> nodes, {
      bool auto = false,
    }) => {
      'remarks': name,
      'outbounds': [
        ...nodes,
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
      'routing': {
        'domainStrategy': 'AsIs',
        if (auto) 'balancers': [group],
        'rules': [
          {
            'type': 'field',
            'outboundTag': 'direct',
            'domain': ['domain:example.invalid'],
          },
          {
            'type': 'field',
            if (auto) 'balancerTag': 'best' else 'outboundTag': 'proxy',
            'network': auto ? 'udp,tcp' : 'tcp,udp',
          },
        ],
      },
    };
    final named = [
      row('Own', [own]),
      row('Partner', [partner]),
    ];
    final auto = row('Auto', [
      {...own, 'tag': 'own-1'},
      {...partner, 'tag': 'partner-1'},
    ], auto: true);
    SubscriptionImport parse() =>
        parseSubscription(jsonEncode([auto, ...named]), fullXray: true);
    final full = parse();
    final compact = parseSubscription(
      base64.encode(
        utf8.encode(
          'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443?'
          'security=reality&sni=front.invalid&fp=chrome&pbk=${'A' * 43}#Own',
        ),
      ),
    );
    expect(isExpandedFeed(compact, full), isTrue);
    expect(full.profiles.map((p) => p.sni), ['front.invalid', 'other.invalid']);
    expect(full.autoTransports, {
      for (final p in full.profiles) subscriptionTransportDigest(p.uri),
    });
    expect(full.unsupportedRouting, isFalse);
    expect(full.routing!.rules.map((r) => (r['action'], r['value'])), [
      ('direct', 'example.invalid'),
      ('proxy', 'tcp'),
      ('proxy', 'udp'),
    ]);

    final outbounds = auto['outbounds'] as List;
    outbounds.add(_node(tag: 'independent', sni: 'third.invalid'));
    expect(parse().unsupportedRouting, isTrue);
    outbounds.removeLast();
    final strategy = group.remove('strategy');
    expect(parse().unsupportedRouting, isTrue);
    group['strategy'] = strategy;

    for (final selectors in [
      ['own-', 'partner-', 'direct'],
      ['own-', 'own-1'],
      ['own-', 'partner-', 'partner-'],
      ['own-', 'missing'],
      ['own-', 'Partner-'],
    ]) {
      group['selector'] = selectors;
      final rejected = parse();
      expect(rejected.routing, isNull);
      expect(rejected.unsupportedRouting, isTrue);
      expect(
        rejected.profiles.map((p) => p.sni),
        containsAll(['front.invalid', 'other.invalid']),
      );
    }
  });

  test('inline tuning stays opt-in, unambiguous and bounded', () {
    expect(
      () => parseSubscription(jsonEncode(_node(xhttp: _tuning))),
      throwsFormatException,
    );
    for (final options in <Map<String, Object>>[
      {..._tuning, 'extra': {}},
      {..._tuning, 'extra': _tuning},
      {..._tuning, 'xPaddingBytes': '100-4097'},
      {..._tuning, 'XMUX': {}},
      {'xmux': _tuning['xmux']!},
    ]) {
      final body = jsonEncode([_node(), _node(xhttp: options)]);
      expect(
        () => parseSubscription(body, fullXray: true),
        throwsFormatException,
      );
    }
  });

  test('a server fallback and an explicit title share a collision domain', () {
    final rows = [
      _node(),
      {
        'remarks': 'edge.invalid',
        'outbounds': [_node(remarks: 'South')],
      },
      _node(),
    ];
    for (final full in [false, true]) {
      final parsed = parseSubscription(jsonEncode(rows), fullXray: full);
      expect(parsed.profiles.map((p) => p.name), [
        'edge.invalid',
        'edge.invalid · South',
      ]);
    }
  });
}
