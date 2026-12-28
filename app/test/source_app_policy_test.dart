import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

void main() {
  const block = {'type': 'domain', 'value': 'blocked.test', 'action': 'block'};
  const geo = {'type': 'geoip', 'value': 'private', 'action': 'block'};
  const proxy = {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'};
  const approved = RouteProfile('Test', 'rules', [
    proxy,
    block,
    proxy,
    geo,
    proxy,
  ]);
  const path = '/opt/My App';
  SourceAppPolicy apps(SourceAppMode mode) =>
      SourceAppPolicy(mode, [path], windows: false);

  test('missing policy preserves the approved profile by identity', () {
    expect(
      effectiveSourceRouting(approved, SourceAppPolicy.fromJson(null)),
      same(approved),
    );
  });

  test('direct follows the last block and preserves all other priorities', () {
    const direct = {'type': 'process', 'value': path, 'action': 'direct'};
    final policy = apps(SourceAppMode.direct);
    expect(effectiveSourceRouting(approved, policy).rules, [
      proxy,
      block,
      proxy,
      geo,
      direct,
      proxy,
    ]);
    const global = RouteProfile('Test', 'global', [proxy]);
    final result = effectiveSourceRouting(global, policy);
    expect(result.mode, 'rules');
    expect(result.rules, [direct, proxy]);
  });

  test('only keeps every block ahead of apps and transport defaults', () {
    final result = effectiveSourceRouting(approved, apps(SourceAppMode.only));
    expect(result.name, approved.name);
    expect(result.rules, [
      block,
      geo,
      {'type': 'process', 'value': path, 'action': 'proxy'},
      {'type': 'protocol', 'value': 'tcp', 'action': 'direct'},
      {'type': 'protocol', 'value': 'udp', 'action': 'direct'},
    ]);
  });

  test('Windows names retain spelling and ownership across storage', () {
    final input = ['My App.EXE'];
    final policy = SourceAppPolicy(SourceAppMode.only, input, windows: true);
    input.clear();
    expect(policy.processes, ['My App.EXE']);
    expect(() => policy.processes.clear(), throwsUnsupportedError);
    expect(
      SourceAppPolicy.fromJson(policy.toJson(), windows: true).toJson(),
      policy.toJson(),
    );
  });

  test('reject malformed settings and platform mismatches', () {
    for (final raw in [
      false,
      {},
      {
        'mode': 'provider',
        'processes': [path],
      },
      {'mode': 'direct', 'processes': []},
      {
        'mode': 'unknown',
        'processes': [path],
      },
      {
        'mode': 'only',
        'processes': [1],
      },
      {
        'mode': 'only',
        'processes': [path],
        'extra': true,
      },
      for (final name in [
        'app.exe',
        '/proc/self/exe',
        '/a/../b',
        '//share/app',
        '/app ',
      ])
        {
          'mode': 'only',
          'processes': [name],
        },
    ]) {
      expect(
        () => SourceAppPolicy.fromJson(raw, windows: false),
        throwsFormatException,
      );
    }
    for (final names in [
      [path],
      ['CON.exe'],
      ['a.exe', 'A.EXE'],
    ]) {
      expect(
        () => SourceAppPolicy(SourceAppMode.only, names, windows: true),
        throwsFormatException,
      );
    }
  });

  test('enforce limit after composition without truncating blocks', () {
    RouteProfile profile(int count) =>
        RouteProfile('Test', 'rules', List.filled(count, block));
    final only = apps(SourceAppMode.only);
    expect(effectiveSourceRouting(profile(497), only).rules, hasLength(500));
    expect(
      () => effectiveSourceRouting(profile(498), only),
      throwsFormatException,
    );
    expect(
      () => effectiveSourceRouting(profile(500), apps(SourceAppMode.direct)),
      throwsFormatException,
    );
  });
}
