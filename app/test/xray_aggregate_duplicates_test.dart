import 'package:flutter_test/flutter_test.dart';
import 'package:velum/xray_subscription.dart';

Map<String, dynamic> _node(String tag, int id) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': 'edge.invalid',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'network': 'tcp',
    'security': 'tls',
    'tlsSettings': {'serverName': 's$id.invalid'},
  },
};

Map<String, dynamic> _group(String prefix, int count) => {
  'routing': {
    'balancers': [
      {
        'selector': [prefix],
      },
    ],
  },
  'outbounds': [for (var i = 0; i < count; i++) _node('$prefix$i', i)],
};

void main() {
  test('aggregate copies keep the first tag and distinct SNI', () {
    final result = xrayServersFromJson([_group('a', 1), _group('b', 2)]);
    expect(result.autoGroups, 2);
    expect(result.links.map((link) => Uri.parse(link).fragment), ['a0', 'b1']);
  });

  test('count servers after removing repeated group members', () {
    final result = xrayServersFromJson([
      for (final tag in ['a', 'b', 'c']) _group(tag, 180),
    ]);
    expect(result.links, hasLength(180));
    expect(result.autoGroups, 3);
  });

  test('standalone labels survive even after a full aggregate', () {
    final rows = [_group('a', 500), _node('First', 0), _node('Second', 0)];
    expect(() => xrayServersFromJson(rows), throwsFormatException);
    final result = xrayServersFromJson([_group('a', 499), ...rows.skip(1)]);
    expect(result.links, hasLength(500));
    expect(result.links.take(2).map((s) => Uri.parse(s).fragment), [
      'First',
      'Second',
    ]);
  });

  test('reject unsupported settings on a repeated member', () {
    final copy = _group('b', 1);
    copy['outbounds'].single['mux'] = {'enabled': true};
    expect(
      () => xrayServersFromJson([_group('a', 1), copy]),
      throwsFormatException,
    );
  });

  test('raw aggregate input stays bounded even for identical groups', () {
    expect(
      () => xrayServersFromJson(List.filled(5, _group('a', 500))),
      throwsFormatException,
    );
  });
}
