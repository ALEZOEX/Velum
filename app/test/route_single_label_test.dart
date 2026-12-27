import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_preset.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

RouteRule rule(String type, String value, [String action = 'direct']) => {
  'type': type,
  'value': value,
  'action': action,
};

void main() {
  test(
    'typed suffixes preserve first match, label boundaries and warnings',
    () {
      for (final suffix in [
        'ru',
        'su',
        'lan',
        'local',
        'moscow',
        'xn--p1ai',
        'xn--80adxhks',
        'xn--p1acf',
      ]) {
        final rows = routeRules([
          rule('domainExact', 'PRIVATE.$suffix', 'block'),
          rule('domain', suffix.toUpperCase()),
        ], android: true);
        final profile = RouteProfile('Test', 'rules', rows);
        expect(importRouting(exportHapp(profile), android: true).rules, rows);
        expect(hasBroadDirect(rows), isTrue);
        expect(routeImpact(profile, ''), contains('доменную зону'));
        expect(hasBroadDirect([rule('domain', suffix, 'proxy')]), isFalse);
        expect(routeWarnings(rows.reversed.toList()).last, contains('№1'));
        expect(
          previewRoute(rows, domain: 'private.$suffix'),
          contains('Блокировать'),
        );
        expect(
          previewDns(rows, 'private.$suffix'),
          contains('отказ без запроса'),
        );
        for (final name in [suffix, 'cdn.private.$suffix']) {
          expect(previewRoute(rows, domain: name), contains('№2'));
          expect(previewDns(rows, name), contains('прямой резолвер'));
        }
        expect(
          previewRoute(rows, domain: 'site.not$suffix'),
          contains('Совпадений нет'),
        );
        expect(previewDns(rows, 'site.not$suffix'), contains('по умолчанию'));
        for (final name in [suffix, '.$suffix']) {
          expect(() => parseRouteList(name, 'direct'), throwsFormatException);
          expect(() => RoutePreset.except.expand(name), throwsFormatException);
          expect(
            () => previewRoute([], domain: 'site.$suffix', exclusions: name),
            throwsFormatException,
          );
        }
      }
    },
  );

  test('full:localhost is exact and never a broad direct rule', () {
    final rows = [rule('domainExact', 'localhost')];
    final profile = RouteProfile('Test', 'rules', rows);
    expect(importRouting(exportHapp(profile), android: false).rules, rows);
    expect(hasBroadDirect(rows), isFalse);
    expect(previewRoute(rows, domain: 'LOCALHOST'), contains('№1'));
    expect(previewDns(rows, 'localhost'), contains('прямой резолвер'));
    expect(
      previewRoute(rows, domain: 'app.localhost'),
      contains('Совпадений нет'),
    );
    expect(previewDns(rows, 'app.localhost'), contains('по умолчанию'));
  });

  test('unsupported labels and prefix bypasses are rejected', () {
    for (final row in [
      for (final name in [
        'localhost',
        '.ru',
        'ru.',
        '..ru',
        '.xn--p1ai',
        '*.ru',
        '123',
        '456.123',
        'example',
        'com',
        'xn--',
        'xn--fake',
        'xn--80adxhKs',
        'ru\n',
      ])
        rule('domain', name),
      for (final name in [
        'ru',
        'local',
        'xn--p1ai',
        '.localhost',
        'localhost.',
        'example',
        '123',
      ])
        rule('domainExact', name),
    ]) {
      expect(
        () => validateRouteRule(row, android: false, stored: true),
        throwsFormatException,
        reason: row.toString(),
      );
    }
  });
}
