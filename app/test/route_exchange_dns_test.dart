import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';

import 'happ_clipboard_fixture.dart';
import 'incy_clipboard_fixture.dart';

void main() {
  test('INCY DoH endpoints must agree before URI path normalization', () {
    for (final path in ['/other/../dns-query', '/%64ns-query', r'\dns-query']) {
      final input = jsonEncode({
        ...incyClipboardFixture,
        'RemoteDNSDomain': 'https://remote.invalid$path',
      });
      expect(
        () => previewRoutingImport(input, android: false),
        throwsFormatException,
        reason: path,
      );
    }
  });

  test('Clipboard review rejects encoded aliases of DNS hosts', () {
    const remote = 'https://%72emote.invalid/dns-query';
    for (final input in [
      happClipboardLink({'RemoteDNSDomain': remote}),
      jsonEncode({...incyClipboardFixture, 'RemoteDNSDomain': remote}),
    ]) {
      expect(
        () => previewRoutingImport(input, android: false),
        throwsFormatException,
      );
    }
  });

  test('Explicit HTTPS port and mixed-case host remain compatible', () {
    const remote = 'https://Remote.invalid:443/dns-query';
    for (final input in [
      happClipboardLink({'RemoteDNSDomain': remote}),
      jsonEncode({...incyClipboardFixture, 'RemoteDNSDomain': remote}),
    ]) {
      expect(previewRoutingImport(input, android: true).review, isNotNull);
    }
  });

  test('Rules-only copies retain direct and block without implicit bypass', () {
    for (final happ in [true, false]) {
      final input = happ
          ? happClipboardLink()
          : jsonEncode(incyClipboardFixture);
      expect(() => importRouting(input, android: false), throwsFormatException);
      final preview = previewRoutingImport(input, android: false);
      expect(
        preview.review,
        happ ? RoutingReview.happ : RoutingReview.incyWithPrivateBypass,
      );
      final link = happ
          ? exportHapp(preview.profile)
          : exportIncy(preview.profile);
      final data = jsonDecode(
        utf8.decode(base64.decode(base64.normalize(link.split('/add/').last))),
      ) as Map<String, dynamic>;
      final source = happ ? happClipboardFixture : incyClipboardFixture;
      for (final key in ['DirectIp', 'BlockIp', 'DirectSites', 'BlockSites']) {
        expect(data[key], source[key]);
      }
      expect(data['GlobalProxy'], 'true');
      expect(data['FakeDNS'], 'false');
      expect(data['DnsHosts'], isEmpty);
      if (!happ) {
        expect(data['bypassPrivateIPs'], false);
        expect(data['bypassLocalDNS'], false);
      }
      expect(importRouting(link, android: true).rules, preview.profile.rules);
      for (final key in ['fakeDNS', 'directIp', 'BlockIP']) {
        final ambiguous = jsonEncode({...data, key: true});
        expect(
          () => previewRoutingImport(ambiguous, android: true),
          throwsFormatException,
          reason: key,
        );
      }
    }
  });
}
