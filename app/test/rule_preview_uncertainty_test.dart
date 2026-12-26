import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_rules.dart';

RouteRule rule(String type, String value, [String action = 'proxy']) => {
  'type': type,
  'value': value,
  'action': action,
};

void main() {
  test('fully covered direct exclusions cannot change the default action', () {
    for (final (rules, exclusion) in [
      ([rule('domain', 'example.org')], 'cdn.example.org'),
      (
        [rule('cidr', '192.0.2.0/25'), rule('cidr', '192.0.2.128/25')],
        '192.0.2.0/24',
      ),
      (
        [rule('cidr', '2001:db8::/65'), rule('cidr', '2001:db8:0:0:8000::/65')],
        '2001:db8::/64',
      ),
    ]) {
      final matches = <int>[];
      final result = previewRoute(
        rules,
        port: '443',
        exclusions: exclusion,
        onMatch: matches.add,
      );
      expect(
        result,
        startsWith('Через прокси. Первое совпадение не определено'),
      );
      expect(matches, isEmpty);
    }
  });

  test('an uncovered part of a direct exclusion can still win', () {
    for (final (first, exclusion) in [
      (rule('domainExact', 'example.org'), 'example.org'),
      (rule('cidr', '192.0.2.0/25'), '192.0.2.0/24'),
      (rule('cidr', '2001:db8::/65'), '2001:db8::/64'),
    ]) {
      final result = previewRoute([first], port: '443', exclusions: exclusion);
      expect(result, startsWith('Маршрут не определён'));
      expect(result, contains('прямого исключения'));
    }
  });

  test('earlier geo sets keep a known overlap provisional', () {
    for (final geo in [
      rule('geoip', 'ru', 'block'),
      rule('geosite', 'steam', 'block'),
    ]) {
      final rules = [
        geo,
        rule('port', '442-443', 'direct'),
        rule('domainExact', 'cdn.example.org'),
        rule('cidr', '2001:db8::/32'),
      ];
      final matches = <int>[];
      final result = previewRoute(
        rules,
        domain: 'cdn.example.org',
        ip: '2001:db8::1',
        port: '443',
        onMatch: matches.add,
      );
      expect(result, startsWith('Маршрут не определён'));
      expect(result, contains('геобаз'));
      expect(result, contains('правило №2'));
      expect(matches, isEmpty);
    }
  });
}
