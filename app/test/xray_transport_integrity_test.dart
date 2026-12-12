import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/imports.dart';
import 'package:velum/xray_subscription.dart';

const _id = '00000000-0000-4000-8000-000000000001';

// Keep duplicate fields in the source text. A Map would overwrite them.
String _outbound(String fields, {String network = 'xhttp'}) =>
    '''
{
  "protocol":"vless",
  "settings":{"vnext":[{"address":"origin.invalid","port":443,
    "users":[{"id":"$_id","encryption":"none"}]}]},
  "streamSettings":{"network":"$network","security":"tls",$fields}
}
''';

void main() {
  test('Rejects repeated fields before losing a TLS pin, SNI or XHTTP options', () {
    final valid = _outbound('"tlsSettings":{"serverName":"front.invalid"}');
    final pin = '00' * 32;
    for (final fields in [
      '"tlsSettings":{"serverName":"front.invalid","pinnedPeerCertSha256":"$pin"},'
          '"tlsSettings":{"alpn":["h2"]}',
      r'"tlsSettings":{"serverName":"front.invalid","server\u004eame":""}',
      r'"tlsSettings":{"allowInsecure":true},"tls\u0053ettings":{}',
      '"xhttpSettings":{"host":"cdn.invalid","path":"/private"},'
          '"xhttpSettings":{"mode":"stream-up"}',
      '"xhttpSettings":{"path":"/private","path":null}',
    ]) {
      final raw = '[$valid,${_outbound(fields)}]';
      expect(
        () => parseSubscription(raw),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'redacted message',
            'Импорт отменён. В JSON есть повторяющиеся поля.',
          ),
        ),
      );
    }
  });

  test('Rejects Xray dynamic TLS parameters outside the MITM context', () {
    for (final network in ['tcp', 'xhttp']) {
      for (final field in ['"serverName":"fromMitm"', '"alpn":["FROMMITM"]']) {
        final raw = _outbound('"tlsSettings":{$field}', network: network);
        expect(() => xrayLinks(raw), throwsFormatException);
      }
    }
  });

  test(
    'Keeps the TLS name, HTTP Host and path independent across JSON rows',
    () {
      const path = '/a%2Fb/x+y/?x=1&v=%23+2';
      final rows = ['one.invalid', 'two.invalid'].map(
        (name) => _outbound(
          '"tlsSettings":{"serverName":"$name","allowInsecure":false},'
          '"xhttpSettings":{"host":"cdn.invalid:8443","path":"$path"}',
        ),
      );
      final raw = '[${rows.join(',')}]';
      final profiles = parseSubscription(base64.encode(utf8.encode(raw)))
          .profiles;
      expect(profiles.map((profile) => profile.sni), [
        'one.invalid',
        'two.invalid',
      ]);
      for (final profile in profiles) {
        final uri = Uri.parse(profile.uri);
        expect(uri.host, 'origin.invalid');
        expect(uri.queryParameters['sni'], profile.sni);
        expect(uri.queryParameters['host'], 'cdn.invalid:8443');
        expect(uri.queryParameters['path'], path);
        expect(uri.queryParameters['security'], 'tls');
        expect(uri.queryParameters.containsKey('allowInsecure'), isFalse);
      }
    },
  );
}
