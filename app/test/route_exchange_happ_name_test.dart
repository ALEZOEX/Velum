import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_rules.dart';

import 'happ_clipboard_fixture.dart';

const _profile = {
  'GlobalProxy': 'true',
  'DomainStrategy': 'AsIs',
  'DirectSites': [],
  'DirectIp': ['192.0.2.0/24'],
  'ProxySites': [],
  'ProxyIp': [],
  'BlockSites': [],
  'BlockIp': ['192.0.2.1'],
  'RouteOrder': 'block-direct-proxy',
};

String _payload(Map<String, Object?> data) =>
    base64Url.encode(utf8.encode(jsonEncode(data)));

void main() {
  test('Happ links default only the omitted name and retain priority', () {
    final payload = _payload(_profile);
    for (final input in [
      'happ://routing/add/$payload',
      'routing: happ://routing/onadd/$payload',
    ]) {
      final profile = importRouting(input, android: false);
      expect(profile.name, 'Default');
      expect(profile.rules.length, 2);
      for (final (ip, action) in [
        ('192.0.2.1', 'block'),
        ('192.0.2.2', 'direct'),
        ('10.0.0.1', 'proxy'),
      ]) {
        expect(
          previewRoute(profile.rules, ip: ip),
          endsWith(routeActions[action]!),
        );
      }
      final copy = importRouting(exportHapp(profile), android: true);
      expect(copy.toJson(), profile.toJson());
    }
  });

  test('No name fallback for ambiguous sources or incomplete profiles', () {
    final payload = _payload(_profile);
    final incy = {..._profile}..remove('RouteOrder');
    for (final input in [
      payload,
      jsonEncode(_profile),
      'incy://routing/add/${_payload(incy)}',
      'happ://routing/add/${_payload({...happClipboardFixture}..remove('Name'))}',
      for (final name in [null, '', '  ', 1, 'bad/name'])
        'happ://routing/add/${_payload({..._profile, 'Name': name})}',
      for (final key in [
        'GlobalProxy',
        'DomainStrategy',
        'DirectIp',
        'RouteOrder',
      ])
        'happ://routing/add/${_payload({..._profile}..remove(key))}',
    ]) {
      expect(
        () => previewRoutingImport(input, android: true),
        throwsFormatException,
      );
    }
  });
}
