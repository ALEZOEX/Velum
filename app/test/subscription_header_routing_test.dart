import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/subscription_header_routing.dart';
import 'package:velum/subscription_routing.dart';

String _header({
  String scheme = 'happ',
  Map<String, Object> changes = const {},
}) {
  final payload = jsonEncode({
    'Name': 'PrivateMarker',
    'GlobalProxy': 'true',
    'DomainStrategy': 'AsIs',
    'DirectSites': ['domain:direct.example.org'],
    'DirectIp': [],
    'BlockSites': [],
    'BlockIp': [],
    'ProxySites': [],
    'ProxyIp': [],
    if (scheme == 'incy') ...{
      'bypassPrivateIPs': false,
      'bypassLocalDNS': false,
    },
    ...changes,
  });
  return '$scheme://routing/add/${base64.encode(utf8.encode(payload))}';
}

const _fallback = [
  {'action': 'proxy', 'type': 'protocol', 'value': 'tcp'},
  {'action': 'proxy', 'type': 'protocol', 'value': 'udp'},
];

void main() {
  test('Without routing data there is no suggestion or warning', () {
    final result = resolveSubscriptionRouting(
      header: null,
      embedded: null,
      embeddedUnsupported: false,
    );
    expect(result.routing, isNull);
    expect(result.unsupportedRouting, isFalse);
    expect(result.notice, isNull);
  });

  test('Embedded Xray takes precedence even over a malformed header', () {
    const embedded = RouteProfile('Xray', 'rules', _fallback);
    for (final header in [_header(), 'PrivateMarker']) {
      final result = resolveSubscriptionRouting(
        header: header,
        embedded: embedded,
        embeddedUnsupported: false,
      );
      expect(result.routing?.toJson(), embedded.toJson());
      expect(result.unsupportedRouting, isFalse);
      expect(result.notice, isNotNull);
      expect(result.notice, isNot(contains('PrivateMarker')));
    }
  });

  test('Unsupported Xray prevents fallback to a valid header', () {
    final result = resolveSubscriptionRouting(
      header: _header(),
      embedded: null,
      embeddedUnsupported: true,
    );
    expect(result.routing, isNull);
    expect(result.unsupportedRouting, isTrue);
    expect(result.notice, isNotNull);
  });

  for (final scheme in ['happ', 'incy']) {
    test('$scheme rules are stored before both proxy defaults', () {
      final result = resolveSubscriptionRouting(
        header: _header(scheme: scheme),
        embedded: null,
        embeddedUnsupported: false,
      );
      expect(result.unsupportedRouting, isFalse);
      expect(result.notice, isNotNull);
      expect(result.notice, isNot(contains('PrivateMarker')));
      final policy = result.routing!;
      expect(policy.name, 'Xray');
      expect(policy.rules, [
        {'action': 'direct', 'type': 'domain', 'value': 'direct.example.org'},
        ..._fallback,
      ]);
      expect(
        storedSubscriptionRouting(policy.toJson())?.toJson(),
        policy.toJson(),
      );
    });
  }

  test('Reject unsafe or malformed headers without echoing provider data', () {
    for (final header in [
      '',
      'PrivateMarker',
      'routing: ${_header()}',
      _header(scheme: 'unknown'),
      _header().replaceFirst('happ:', 'incy:'),
      _header().split('/add/').last,
      _header(changes: {'GlobalProxy': 'false'}),
      _header(changes: {'FakeDNS': 'true'}),
      _header(changes: {'Geoipurl': 'https://private.invalid/geoip.dat'}),
    ]) {
      final result = resolveSubscriptionRouting(
        header: header,
        embedded: null,
        embeddedUnsupported: false,
      );
      expect(result.routing, isNull);
      expect(result.unsupportedRouting, isTrue);
      expect(result.notice, isNotNull);
      expect(result.notice, isNot(contains('PrivateMarker')));
      if (header.isNotEmpty) expect(result.notice, isNot(contains(header)));
    }
  });

  test('Two slots must remain for the proxy defaults', () {
    for (final count in [498, 499]) {
      final sites = List.generate(count, (i) => 'domain:site$i.example.org');
      final result = resolveSubscriptionRouting(
        header: _header(changes: {'DirectSites': sites}),
        embedded: null,
        embeddedUnsupported: false,
      );
      expect(result.unsupportedRouting, count > 498);
      expect(result.routing?.rules.length, count == 498 ? 500 : null);
      expect(result.notice, isNotNull);
    }
  });
}
