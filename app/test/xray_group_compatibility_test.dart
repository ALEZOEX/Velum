import 'package:flutter_test/flutter_test.dart';
import 'package:velum/xray_subscription.dart';

void main() {
  test('a TCP and UDP network array keeps leastPing membership', () {
    final result = xraySubscriptionMetadata({
      'remarks': 'Авто',
      'outbounds': [
        for (final tag in ['node-1', 'node-2', 'manual'])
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
      ],
      'routing': {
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
            'network': ['tcp', 'udp'],
            'balancerTag': 'best',
          },
        ],
      },
    });

    expect(result.links, hasLength(3));
    expect(result.autoTransports, {
      for (final link in result.links)
        if (Uri.parse(link).host.startsWith('node-'))
          subscriptionTransportDigest(link),
    });
  });
}
