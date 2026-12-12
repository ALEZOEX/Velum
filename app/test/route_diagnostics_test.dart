import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dialogs.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

RouteRule rule(String type, String value, [String action = 'block']) => {
  'type': type,
  'value': value,
  'action': action,
};

void main() {
  final direct = rule('domain', 'example.org', 'direct');

  test('an unresolved address restriction precedes a domain grant', () {
    final rules = [rule('cidr', '192.0.2.0/24'), direct];
    final partial = previewRoute(rules, domain: 'api.example.org');
    expect(partial, contains('Маршрут не определён'));
    expect(partial, contains('правила №1'));
    expect(partial, contains('IP-адрес'));
    expect(partial, isNot(contains('Напрямую')));
    expect(
      previewRoute(rules, domain: 'api.example.org', ip: '192.0.2.2'),
      'Правило №1 · Блокировать',
    );
    expect(
      previewRoute(rules, domain: 'api.example.org', ip: '2001:db8::1'),
      'Правило №2 · Напрямую',
    );
    expect(
      previewRoute(rules.reversed.toList(), domain: 'example.org'),
      'Правило №1 · Напрямую',
    );
  });

  test('GeoIP and GeoSite cannot be skipped when a probe field is absent', () {
    final geoIP = rule('geoip', 'ru');
    final geoSite = rule('geosite', 'epicgames');
    for (final result in [
      previewRoute([geoIP, direct], domain: 'example.org'),
      previewRoute([geoIP, direct], domain: 'example.org', ip: '192.0.2.1'),
      previewRoute([geoSite, rule('port', '443', 'direct')], port: '443'),
    ]) {
      expect(result, contains('геобаз'));
      expect(result, contains('№1'));
      expect(result, isNot(contains('Напрямую')));
    }
    expect(
      previewRoute([direct, geoIP], domain: 'example.org'),
      'Правило №1 · Напрямую',
    );
  });

  test('transport and sniffed protocol are independent inputs', () {
    final rules = [rule('protocol', 'tls'), rule('protocol', 'tcp', 'direct')];
    expect(previewRoute(rules, transport: 'tcp'), contains('укажите протокол'));
    expect(
      previewRoute(rules.reversed.toList(), protocol: 'tls'),
      contains('укажите транспорт'),
    );
    expect(
      previewRoute(rules, transport: 'tcp', protocol: 'http'),
      'Правило №2 · Напрямую',
    );
    expect(
      previewRoute(rules, transport: 'tcp', protocol: 'tls'),
      'Правило №1 · Блокировать',
    );
  });

  test('process_name matches basename of process_path, preserving case', () {
    final name = rule('process', 'Launcher');
    final path = rule('process', '/opt/Launcher', 'direct');
    expect(
      previewRoute([name, path], process: '/opt/Launcher'),
      'Правило №1 · Блокировать',
    );
    expect(routeWarnings([name, path]).last, contains('№1'));
    expect(routeWarnings([path, name]).last, isNull);
    expect(
      previewRoute([path, name], process: 'Launcher'),
      contains('полный путь'),
    );
    expect(
      previewRoute([path, name], process: '/usr/bin/Launcher'),
      'Правило №2 · Блокировать',
    );
    expect(
      previewRoute([name, path], process: '/opt/launcher'),
      'Совпадений нет · Через прокси',
    );
  });

  test('missing inputs can affect exclusions and the final outbound', () {
    final rules = [rule('port', '443')];
    expect(
      previewRoute(rules, domain: 'example.org', exclusions: 'example.org'),
      contains('укажите порт'),
    );
    expect(
      previewRoute([], domain: 'example.org', exclusions: '192.0.2.0/24'),
      contains('укажите IP-адрес'),
    );
    expect(
      previewRoute(rules, port: '443', exclusions: 'example.org'),
      'Правило №1 · Блокировать',
    );
  });

  test('an unknown first match can still have a definite action', () {
    final first = rule('process', 'Browser', 'direct');
    final same = previewRoute([first, direct], domain: 'example.org');
    expect(same, startsWith('Напрямую'));
    expect(same, contains('укажите процесс'));
    expect(same, isNot(contains('Маршрут не определён')));

    final conflict = previewRoute([
      first,
      rule('port', '443'),
      direct,
    ], domain: 'example.org');
    expect(conflict, contains('Маршрут не определён'));
    expect(conflict, contains('правила №2 укажите порт'));
    expect(conflict, isNot(contains('Напрямую')));
  });

  test('DNS explains the first domain match, independently of IP or port', () {
    final rules = [
      rule('port', '443'),
      rule('geoip', 'ru'),
      rule('domain', 'a.example.org', 'proxy'),
      direct,
    ];
    expect(
      previewDns(rules, 'A.EXAMPLE.ORG'),
      contains('через прокси по правилу №3'),
    );
    expect(
      previewDns(rules, 'b.example.org'),
      contains('прямой резолвер по правилу №4'),
    );
    expect(
      previewDns([rule('domain', 'example.org')], 'a.example.org'),
      contains('без запроса'),
    );
    expect(
      previewDns([rule('geosite', 'google'), direct], 'example.org'),
      contains('нужен GeoSite'),
    );
    expect(
      previewDns([direct, rule('geosite', 'google')], 'example.org'),
      contains('резолвер по правилу №1'),
    );
    expect(previewDns([direct], 'otherexample.org'), contains('по умолчанию'));
    expect(() => previewDns([], 'wrong domain'), throwsFormatException);
  });

  testWidgets('global skips stored rules but still checks direct exclusions', (
    tester,
  ) async {
    final client = VelumClient()..exclusions = 'example.org';
    addTearDown(client.dispose);
    final profile = RouteProfile('Lab', 'global', [
      rule('domain', 'example.org'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showRoutePreview(context, client, profile),
            child: const Text('Preview'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('Домен'));
    for (final (domain, answer) in [
      ('example.org', 'Прямое исключение · Напрямую'),
      ('example.net', 'Совпадений нет · Через прокси'),
    ]) {
      await tester.enterText(field, domain);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Проверить'));
      await tester.tap(find.text('Проверить'));
      await tester.pumpAndSettle();
      expect(find.text(answer), findsOneWidget);
      expect(
        find.textContaining('DNS · через прокси по умолчанию'),
        findsOneWidget,
      );
    }
  });
}
