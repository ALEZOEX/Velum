import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

import 'happ_clipboard_fixture.dart';
import 'incy_clipboard_fixture.dart';

void main() {
  test('Clipboard DoH host must be a name, even with matching DnsHosts', () {
    for (final host in ['192.0.2.3', 'bad host.invalid', 'bad..invalid']) {
      final remote = 'https://$host/dns-query';
      for (final input in [
        happClipboardLink({
          'RemoteDNSDomain': remote,
          'DnsHosts': {host: '192.0.2.1', 'domestic.invalid': '192.0.2.2'},
        }),
        jsonEncode({...incyClipboardFixture, 'RemoteDNSDomain': remote}),
      ]) {
        expect(
          () => previewRoutingImport(input, android: false),
          throwsFormatException,
          reason: host,
        );
      }
    }
  });

  test('A trailing root dot cannot make the same Happ resolver distinct', () {
    final link = happClipboardLink({
      'RemoteDNSDomain': 'https://domestic.invalid./dns-query',
      'DnsHosts': {
        'domestic.invalid.': '192.0.2.1',
        'domestic.invalid': '192.0.2.2',
      },
    });
    expect(
      () => previewRoutingImport(link, android: false),
      throwsFormatException,
    );
  });

  test('Happ priority survives overlap regardless of JSON field order', () {
    for (final order in [
      'block-proxy-direct',
      'block-direct-proxy',
      'proxy-block-direct',
      'proxy-direct-block',
      'direct-block-proxy',
      'direct-proxy-block',
    ]) {
      final input = jsonEncode({
        'Name': 'Overlap',
        'GlobalProxy': 'true',
        'DomainStrategy': 'AsIs',
        'DirectIp': ['0.0.0.0/0'],
        'ProxyIp': ['255.255.255.254/31'],
        'BlockIp': ['255.255.255.255/32'],
        'DirectSites': ['domain:example.org'],
        'ProxySites': ['domain:login.example.org'],
        'BlockSites': ['full:LOGIN.example.org'],
        'RouteOrder': order,
      });
      final profile = importRouting(input, android: false);
      final copy = importRouting(exportHapp(profile), android: true);
      expect(copy.rules, profile.rules);
      for (final (domain, ip, matches) in [
        ('login.example.org', '255.255.255.255', {'block', 'proxy', 'direct'}),
        ('child.login.example.org', '255.255.255.254', {'proxy', 'direct'}),
        ('example.org', '0.0.0.0', {'direct'}),
      ]) {
        final winner = order.split('-').firstWhere(matches.contains);
        expect(
          previewRoute(copy.rules, domain: domain, ip: ip),
          endsWith(routeActions[winner]!),
          reason: '$order / $domain / $ip',
        );
      }
    }
  });

  test('INCY rejects a shared last address but allows adjacent networks', () {
    for (final directFirst in [false, true]) {
      RouteProfile profile(String ip) {
        final direct = {
          'action': 'direct',
          'type': 'cidr',
          'value': '255.255.255.254/31',
        };
        final block = {'action': 'block', 'type': 'ip', 'value': ip};
        return RouteProfile(
          'Edge',
          'rules',
          directFirst ? [direct, block] : [block, direct],
        );
      }

      final adjacent = profile('255.255.255.253');
      final link = exportIncy(adjacent);
      expect(importRouting(link, android: false).rules, adjacent.rules);
      expect(
        () => exportIncy(profile('255.255.255.255')),
        throwsFormatException,
      );
      final payload = utf8.decode(base64.decode(link.split('/add/').last));
      final overlap = payload.replaceFirst(
        '255.255.255.253',
        '255.255.255.255',
      );
      expect(
        () => importRouting(overlap, android: true),
        throwsFormatException,
      );
    }
  });
}
