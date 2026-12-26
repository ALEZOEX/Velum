import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_rules.dart';

RouteRule rule(String type, String value, [String action = 'direct']) => {
  'type': type,
  'value': value,
  'action': action,
};

void main() {
  test('a direct path is an exception to a later process name block', () {
    final rules = [
      rule('process', '/opt/Launcher'),
      rule('process', 'Launcher', 'block'),
    ];
    final hints = <int, String>{};
    expect(
      routeWarnings(rules, onPartialConflict: (i, hint) => hints[i] = hint),
      [null, null],
    );
    expect(hints.keys, [1]);
    expect(hints[1], contains('№1 · Напрямую'));
    expect(previewRoute(rules, process: '/opt/Launcher'), contains('№1'));
    expect(previewRoute(rules, process: '/bin/Launcher'), contains('№2'));
    expect(routeWarnings(rules.reversed.toList()).last, contains('№1'));
  });

  test('ignore hidden paths, case differences and unrelated criteria', () {
    final hints = <int>[];
    final warnings = routeWarnings([
      rule('process', '/opt/Launcher', 'block'),
      rule('process', '/opt/Launcher'),
      rule('process', '/bin/launcher'),
      rule('domain', 'example.org'),
      rule('port', '1-65535'),
      rule('cidr', '0.0.0.0/0'),
      rule('process', 'Launcher', 'block'),
    ], onPartialConflict: (i, _) => hints.add(i));
    expect(warnings[1], contains('№1'));
    expect(warnings.last, isNull);
    expect(hints, isEmpty);
  });

  test('unreachable blocks cannot make a partial preview uncertain', () {
    for (final (wide, narrow) in [
      (rule('process', 'Launcher'), rule('process', '/bin/Launcher', 'block')),
      (
        rule('domain', 'example.org'),
        rule('domainExact', 'a.example.org', 'block'),
      ),
      (rule('cidr', '192.0.2.0/24'), rule('ip', '192.0.2.1', 'block')),
      (rule('port', '440-450'), rule('port', '443', 'block')),
      (rule('geosite', 'example'), rule('geosite', 'example', 'block')),
    ]) {
      final match = rule('protocol', 'tcp');
      expect(
        previewRoute([wide, narrow, match], transport: 'tcp'),
        startsWith('Напрямую'),
      );
      expect(
        previewRoute([narrow, wide, match], transport: 'tcp'),
        startsWith('Маршрут не определён'),
      );
    }
  });

  test('partial coverage and distinct geos preserve uncertainty', () {
    final rules = [
      rule('port', '440-445'),
      rule('port', '446-450'),
      rule('port', '440-451', 'block'),
      rule('protocol', 'tcp'),
    ];
    expect(
      previewRoute(rules, transport: 'tcp'),
      contains('правила №3 укажите порт'),
    );
    rules[2] = rule('port', '440-450', 'block');
    expect(previewRoute(rules, transport: 'tcp'), startsWith('Напрямую'));
    rules.insert(0, rule('geoip', 'example', 'block'));
    expect(previewRoute(rules, transport: 'tcp'), contains('геобаз'));
  });
}
