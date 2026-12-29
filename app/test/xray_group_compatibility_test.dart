import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_xray_rules.dart';
import 'package:velum/xray_subscription.dart';

Map<String, dynamic> _record(
  List<Object?> network, {
  bool auto = true,
  bool direct = false,
}) {
  return {
    'remarks': 'Авто',
    'outbounds': [
      for (final tag in (auto ? ['node-1', 'node-2'] : ['proxy']))
        {
          'tag': tag,
          'protocol': 'vless',
          'settings': {
            'address': '$tag.invalid',
            'port': 443,
            'id': '00000000-0000-4000-8000-000000000001',
          },
          'streamSettings': {'security': 'tls'},
        },
      {'tag': 'direct', 'protocol': 'freedom'},
    ],
    'routing': {
      if (auto)
        'balancers': [
          {
            'tag': 'best',
            'selector': ['node-'],
            'strategy': {'type': 'leastPing'},
          },
        ],
      'rules': [
        {
          'type': 'field',
          'network': network,
          if (direct)
            'outboundTag': 'direct'
          else if (auto)
            'balancerTag': 'best'
          else
            'outboundTag': 'proxy',
        },
      ],
    },
  };
}

void main() {
  test('both network orders keep leastPing membership and proxy rules', () {
    for (final network in [
      ['tcp', 'udp'],
      ['udp', 'tcp'],
      // The pinned Xray sends both protocols through this rule. The Linux
      // loopback fixture checks the source of each returned packet.
      ['TCP', 'udp'],
      ['uDp', 'Tcp'],
    ]) {
      final group = _record(network);
      final result = xraySubscriptionMetadata(group);
      expect(result.links, hasLength(2));
      expect(
        result.autoTransports,
        result.links.map(subscriptionTransportDigest).toSet(),
      );
      for (final row in [group, _record(network, auto: false)]) {
        final rules = sharedXrayRouting(row)!.rules;
        expect(rules.map((rule) => rule['value']), ['tcp', 'udp']);
        expect(rules.map((rule) => rule['action']), everyElement('proxy'));
      }
    }
  });

  test('partial or malformed arrays cannot authorize a catch-all', () {
    for (final network in <List<Object?>>[
      [],
      ['tcp'],
      ['udp'],
      ['tcp', 'tcp'],
      ['udp', 'udp'],
      ['tcp', 'udp', 'tcp'],
      ['tcp', 'udp', 'other'],
      ['tcp', null],
      [1, 'udp'],
      ['TCP ', 'udp'],
      ['tcp,udp'],
      ['TCP', 'udp,tcp'],
    ]) {
      expect(
        xraySubscriptionMetadata(_record(network)).autoTransports,
        isEmpty,
      );
      for (final auto in [true, false]) {
        expect(
          () => sharedXrayRouting(_record(network, auto: auto)),
          throwsFormatException,
        );
      }
    }
  });

  test('an explicit direct fallback never authorizes Auto or proxy rules', () {
    for (final auto in [true, false]) {
      final row = _record(['tcp', 'udp'], auto: auto, direct: true);
      expect(xraySubscriptionMetadata(row).autoTransports, isEmpty);
      expect(() => sharedXrayRouting(row), throwsFormatException);
    }
  });
}
