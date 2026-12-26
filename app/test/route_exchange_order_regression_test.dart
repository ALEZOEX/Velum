import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_rules.dart';

import 'happ_clipboard_fixture.dart';
import 'incy_clipboard_fixture.dart';

void main() {
  test('Happ review keeps mixed matches ahead of local exclusions', () {
    const groups = {
      'RouteOrder': 'direct-proxy-block',
      'DirectSites': ['full:login.example.org'],
      'DirectIp': ['192.0.2.1'],
      'ProxySites': ['domain:api.example.org'],
      'ProxyIp': ['192.0.2.0/28'],
      'BlockSites': ['domain:example.org'],
      'BlockIp': ['192.0.2.0/24'],
    };
    final preview = previewRoutingImport(
      happClipboardLink(groups),
      android: false,
    );
    expect(preview.review, RoutingReview.happ);
    final link = exportHapp(preview.profile, header: true);
    final payload = jsonDecode(
      utf8.decode(
        base64Url.decode(base64Url.normalize(link.split('/add/').last)),
      ),
    );
    for (final entry in groups.entries) {
      expect(payload[entry.key], entry.value, reason: entry.key);
    }
    final copy = importRouting(link, android: true);
    expect(copy.rules, preview.profile.rules);
    for (final (domain, ip, action, matches) in [
      ('login.example.org', '192.0.2.2', 'direct', [0, 3, 4, 5]),
      ('api.example.org', '192.0.2.1', 'direct', [1, 2, 3, 4, 5]),
      ('child.login.example.org', '192.0.2.2', 'proxy', [3, 4, 5]),
      ('child.api.example.org', '192.0.2.16', 'proxy', [2, 4, 5]),
      ('child.login.example.org', '192.0.2.16', 'block', [4, 5]),
      ('other.invalid', '192.0.2.16', 'block', [5]),
      ('local.invalid', '203.0.113.1', 'direct', <int>[]),
      ('other.invalid', '198.51.100.1', 'direct', <int>[]),
    ]) {
      final seen = <int>[];
      final result = previewRoute(
        copy.rules,
        domain: domain,
        ip: ip,
        exclusions: 'example.org, local.invalid\n198.51.100.0/24, 192.0.2.0/24',
        onMatch: seen.add,
      );
      expect(seen, matches, reason: '$domain / $ip');
      expect(result, endsWith(routeActions[action]!), reason: '$domain / $ip');
    }
  });

  test('INCY review preserves explicit exceptions without adding bypasses', () {
    final preview = previewRoutingImport(
      jsonEncode({
        ...incyClipboardFixture,
        'DirectIp': ['198.51.100.0/25', '198.51.100.128/32'],
        'ProxyIp': ['198.51.100.129'],
        'BlockIp': ['198.51.100.130/31'],
      }),
      android: false,
    );
    expect(preview.review, RoutingReview.incyWithPrivateBypass);
    final link = exportIncy(preview.profile);
    final copy = importRouting(link, android: true);
    expect(copy.rules, preview.profile.rules);
    expect(copy.rules.map((rule) => rule['value']), [
      '198.51.100.130/31',
      '198.51.100.129',
      '198.51.100.0/25',
      '198.51.100.128/32',
    ]);
    expect(
      previewRoute(copy.rules, ip: '10.0.0.1'),
      endsWith(routeActions['proxy']!),
    );
    expect(exportIncy(copy), link);
  });

  test('Manual review cannot discard keywords or guess INCY priority', () {
    for (final input in [
      happClipboardLink({
        'DirectSites': ['full:login.example.org', 'keyword:login'],
        'BlockSites': ['domain:example.org'],
      }),
      jsonEncode({
        ...incyClipboardFixture,
        'DirectSites': ['keyword:login'],
      }),
      jsonEncode({
        ...incyClipboardFixture,
        'DirectIp': ['192.0.2.1'],
        'ProxyIp': ['192.0.2.0/28'],
        'BlockIp': ['192.0.2.0/24'],
      }),
    ]) {
      expect(
        () => previewRoutingImport(input, android: false),
        throwsFormatException,
      );
    }
  });
}
