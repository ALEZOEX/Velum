import 'package:flutter_test/flutter_test.dart';
import 'package:velum/server_transport.dart';
import 'package:velum/subscription_parse.dart';

void main() {
  test('HTTP/3 counts as XHTTP without enabling TCP probes', () async {
    const endpoint =
        'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443';
    const tls = 'security=tls&alpn=h3&sni=front.invalid';
    final feed = await parseFetchedSubscription(
      '$endpoint?type=xhttp&$tls#A\n'
          '$endpoint?type=splithttp&$tls#B\n'
          'hy2://test@other.invalid:443#C',
      'feed',
      preview: true,
    );
    expect(feed.counts, (withSni: 2, tcp: 0, xhttp: 2));
    final rows = feed.parsed.profiles;
    expect(rows.map((p) => p.tcpProbeSupported), everyElement(isFalse));
    expect(rows.map((p) => serverTransport(p).name), ['XHTTP', 'XHTTP', 'UDP']);
    expect(serverTransport(rows.first).security, ['TLS']);
  });
}
