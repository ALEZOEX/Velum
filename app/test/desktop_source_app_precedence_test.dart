import 'package:flutter_test/flutter_test.dart';
import 'package:velum/desktop_source_apps.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

void main() {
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
