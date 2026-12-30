import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/desktop_source_apps.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

void main() {
  const shadowed = RouteProfile('Game', 'rules', [
    {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
    {'type': 'domain', 'value': 'example.invalid', 'action': 'direct'},
    {'type': 'protocol', 'value': 'udp', 'action': 'block'},
  ]);
  const games = ['/opt/game', '/opt/launcher'];

  test('both transport rules hide app choices in the editor and summary', () {
    final apps = SourceAppPolicy(SourceAppMode.direct, games, windows: false);
    final approved = effectiveSourceRouting(shadowed, apps);
    expect(approved.rules.take(3), shadowed.rules);
    final source = Subscription(
      id: 'a',
      title: 'Source',
      url: 'https://provider.invalid/feed',
      sourceApps: apps,
      approvedRouting: shadowed,
    );
    final notice = directAppNotice(shadowed.rules, games);
    expect(notice, contains('№ 1 (TCP) — Через прокси'));
    expect(notice, contains('№ 3 (UDP) — Блокировать'));
    for (final text in [notice, sourceTrafficNotice(source)]) {
      expect(text, contains('Исключение не изменит маршрут TCP и UDP'));
      expect(text, isNot(contains('/opt/')));
    }
  });

  test('a partial conflict is distinct from complete coverage', () {
    const rules = [
      {'type': 'process', 'value': 'game', 'action': 'proxy'},
      {'type': 'protocol', 'value': 'udp', 'action': 'block'},
      {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
    ];
    final notice = directAppNotice(rules, games);
    expect(notice, contains('1 из 2'));
    expect(notice, isNot(contains('№ 3')));
    expect(
      directAppNotice(rules, ['/opt/launcher']),
      isNot(contains('не изменит маршрут')),
    );
    expect(
      directAppNotice(shadowed.rules, const []),
      isNot(contains('не изменит маршрут')),
    );
  });

  test('only unconditional selectors before the insertion point count', () {
    final rules = [
      for (final value in ['http', 'tls', 'quic'])
        {'type': 'protocol', 'value': value, 'action': 'proxy'},
      {'type': 'domain', 'value': 'example.invalid', 'action': 'block'},
    ];
    expect(
      directAppNotice(rules, games),
      isNot(contains('не изменит маршрут')),
    );
    expect(
      directAppNotice(shadowed.rules.take(2).toList(), games),
      contains('если система определит процесс'),
    );
  });

  test('coverage includes rules beyond the three examples shown', () {
    final rules = [
      for (final name in ['a', 'b', 'c', 'd'])
        {'type': 'process', 'value': name, 'action': 'block'},
    ];
    final result = directAppNotice(rules, [
      '/opt/a',
      '/opt/b',
      '/opt/c',
      '/opt/d',
      '/usr/bin/d',
      '/opt/other',
    ]);
    expect(result, contains('5 из 6'));
    expect(result, isNot(contains('№ 4 (процесс)')));
    expect(result, isNot(contains('/opt/')));
  });

  test('direct preview follows insertion and reports only earlier matches', () {
    const approved = RouteProfile('Game', 'rules', [
      {'type': 'process', 'value': 'game.exe', 'action': 'proxy'},
      {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
      {'type': 'domain', 'value': 'example.invalid', 'action': 'block'},
      {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
    ]);
    final apps = SourceAppPolicy(SourceAppMode.direct, [
      'game.exe',
    ], windows: true);
    final effective = effectiveSourceRouting(approved, apps);
    expect(effective.rules[3]['value'], 'game.exe');
    final notice = directAppNotice(approved.rules, apps.processes);
    expect(notice, contains('после последней блокировки (№ 3)'));
    expect(notice, contains('№ 1 (процесс) — Через прокси'));
    expect(notice, isNot(contains('TCP')));
    final other = directAppNotice(approved.rules, ['Game.exe']);
    expect(other, contains('№ 2 (UDP) — Через прокси'));
    expect(other, isNot(contains('№ 1')));
    expect(
      directAppNotice(approved.rules.take(2).toList(), apps.processes),
      contains('первым'),
    );
  });

  test('a basename covers a Linux path but another full path does not', () {
    final notice = directAppNotice(
      const [
        {'type': 'process', 'value': '/opt/game', 'action': 'proxy'},
        {'type': 'process', 'value': 'game', 'action': 'block'},
      ],
      ['/usr/bin/game'],
    );
    expect(notice, contains('№ 2 (процесс) — Блокировать'));
    expect(notice, isNot(contains('№ 1')));
  });
}
