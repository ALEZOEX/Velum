import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/wireguard.dart';

const _config = '''
[Interface]
PrivateKey=AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=
Address=10.77.0.2/24
Address=fd20::2/64
DNS=fd20::1
[Peer]
PublicKey=AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=
AllowedIPs=10.77.0.0/24
AllowedIPs=fd20::/64, 2001:db8:1::/48
Endpoint=[2001:0DB8:0:0:0:0:0:1]:00080
''';

String _profile(String authority) =>
    'wireguard://$authority/${base64Url.encode(utf8.encode(_config)).replaceAll('=', '')}';

void main() {
  test('canonical authority preserves dual-stack directives verbatim', () {
    final raw = _profile('[2001:db8::1]:80');
    expect(wireGuardConfig(storedWireGuard(raw).uri), _config);
  });

  test('reject authority aliases that Go Decode cannot load', () {
    for (final authority in [
      '[2001:0db8:0:0:0:0:0:1]:80',
      '[2001:db8::1]:080',
    ]) {
      expect(() => storedWireGuard(_profile(authority)), throwsFormatException);
    }
  });
}
