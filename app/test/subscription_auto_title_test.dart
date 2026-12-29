import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/models.dart';

SubscriptionImport _parse(
  String? remarks, {
  String? name,
  String selector = 'node',
}) => parseSubscription(
  jsonEncode({
    'remarks': ?remarks,
    'name': ?name,
    'routing': {
      'balancers': [
        {
          'tag': 'best',
          'selector': [selector],
          'strategy': {'type': 'leastPing'},
        },
      ],
    },
    'outbounds': [
      {
        'tag': 'node',
        'protocol': 'vless',
        'settings': {
          'address': 'edge.invalid',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {
          'security': 'tls',
          'tlsSettings': {'serverName': 'edge.invalid'},
        },
      },
    ],
  }),
  fullXray: true,
);

void main() {
  test('Auto title follows the selected row through save and refresh', () {
    const title = 'Quantum | Авто';
    const source = Subscription(
      id: 'a',
      url: 'https://a.invalid',
      title: 'Feed',
    );
    Subscription refresh(Subscription current, SubscriptionImport feed) =>
        current.copyWith(
          autoTransports: feed.autoTransports,
          autoTitle: feed.autoTitle,
        );
    final saved = refresh(source, _parse(' $title ', name: 'Other'));
    expect(saved.copyWith(title: 'New').toJson()['autoTitle'], title);
    expect(_parse(null, name: title).autoTitle, title);
    expect(refresh(saved, _parse(null)).toJson(), isNot(contains('autoTitle')));
    expect(_parse(title, selector: 'missing').autoTitle, isEmpty);
  });

  test('unsafe labels fall back without disabling membership', () {
    for (final title in [
      'https://edge.invalid',
      'key=hidden',
      '00000000-0000-4000-8000-000000000001',
      'Auto\u202e',
      'Я ' * 60,
    ]) {
      final result = _parse(title);
      expect(result.autoTransports, isNotEmpty);
      expect(result.autoTitle, isEmpty);
    }
  });

  test('control characters still reject the entire invalid record', () {
    expect(() => _parse('Auto\n'), throwsFormatException);
  });
}
