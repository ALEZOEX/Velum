import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_exchange.dart';

import 'happ_clipboard_fixture.dart';
import 'incy_clipboard_fixture.dart';

void main() {
  test(
    'Clipboard review requires whole IPv4 literals even in paired fields',
    () {
      for (final suffix in ['\u0000', '\u0000.invalid']) {
        final ip = '192.0.2.1$suffix';
        for (final input in [
          happClipboardLink({
            'RemoteDNSIP': ip,
            'DnsHosts': {'remote.invalid': ip, 'domestic.invalid': '192.0.2.2'},
          }),
          jsonEncode({
            ...incyClipboardFixture,
            'RemoteDNSIP': ip,
            'RemoteDns': 'https://$ip/dns-query',
          }),
          jsonEncode({
            ...incyClipboardFixture,
            'DomesticDNSIP': ip,
            'DomesticDns': ip,
          }),
        ]) {
          expect(
            () => previewRoutingImport(input, android: false),
            throwsFormatException,
          );
        }
      }
    },
  );

  test(
    'Escaped duplicate fields cannot replace reviewed routing decisions',
    () {
      String link(String json) =>
          'happ://routing/add/${base64Url.encode(utf8.encode(json))}';
      final happ = jsonEncode(happClipboardFixture);
      final incy = jsonEncode(incyClipboardFixture);
      expect(
        previewRoutingImport(link(happ), android: false).review,
        RoutingReview.happ,
      );
      expect(
        previewRoutingImport(incy, android: true).review,
        RoutingReview.incyWithPrivateBypass,
      );
      for (final input in [
        link(
          happ.replaceFirst('{', r'{"Route\u004frder":"direct-proxy-block",'),
        ),
        link(happ.replaceFirst('{', r'{"Block\u0053ites":[], ')),
        incy.replaceFirst('{', r'{"bypassPrivate\u0049Ps":false,'),
        incy.replaceFirst('{', r'{"Direct\u0049p":["203.0.113.8"],'),
      ]) {
        expect(
          () => previewRoutingImport(input, android: true),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('повторяющиеся поля'),
            ),
          ),
        );
      }
    },
  );
}
