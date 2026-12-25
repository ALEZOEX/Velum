import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/wireguard.dart';

const _endpoint = '[2001:db8::1]:51820';
const _prefix = 'wireguard://$_endpoint/';
const _source =
    '\uFEFF# Тест\r\n'
    '\t[interface] # local\r\n'
    'PrivateKey=synthetic-secret\r\n'
    'Address=10.77.0.2/24\r\n'
    'DNS=10.77.0.1\r\n'
    '[Peer]\r\n'
    'PublicKey=synthetic-public\r\n'
    'Endpoint=$_endpoint\r\n'
    'AllowedIPs=10.77.0.0/24\r\n';

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

void main() {
  test(
    'desktop backup preserves BOM, CRLF and fingerprint on revalidation',
    () async {
      final directory = Directory.systemTemp.createTempSync('velum-wg-backup-');
      addTearDown(() => directory.deleteSync(recursive: true));
      var validations = 0;
      final client = VelumClient(
        directory: directory,
        daemonRequest: (method, body) async {
          expect(method, 'wireguard');
          expect(body?['config'] == _source, isTrue);
          validations++;
          return {'endpoint': _endpoint};
        },
      );
      addTearDown(client.dispose);
      await client.importWireGuard(_source);
      final original = client.profiles.single;
      final backup = client.exportBackup();
      await client.remove(0);
      await client.restoreBackup(backup);
      expect(validations, 2);
      expect(client.profiles.single.fingerprint, original.fingerprint);
      expect(client.profiles.single.uri == original.uri, isTrue);
    },
  );

  test(
    'private URI checks UTF-8 bytes and unpadded Base64URL on every read',
    () {
      final start = utf8.encode('$_source#');
      final full = [
        ...start,
        ...List.filled(wireGuardLimit - start.length, 0x78),
      ];
      final raw = '$_prefix${_encode(full)}';
      final stored = storedWireGuard(raw);
      expect(utf8.encode(wireGuardConfig(stored.uri)), orderedEquals(full));
      final rejected = throwsA(
        isA<FormatException>()
            .having((error) => error.source, 'source', isNull)
            .having(
              (error) => error.message,
              'message',
              'Повреждён профиль WireGuard.',
            ),
      );
      for (final invalid in [
        '$_prefix${_encode([...full, 0x78])}',
        '$_prefix${_encode([...start, 0xff])}',
        '$_prefix${_encode(utf8.encode('wireguard://192.0.2.1:51820/QQ'))}',
        '$_prefix${_encode(utf8.encode('synthetic-secret'))}',
        _prefix,
        '${_prefix}A',
        '${raw.substring(0, raw.length - 1)}B',
        '$raw==',
        '$raw?synthetic-secret',
        '$raw#synthetic-secret',
        raw.replaceFirst(_endpoint, 'example.org:51820'),
        raw.replaceFirst(_endpoint, '[2001:db8::1]:0'),
        raw.replaceFirst(_endpoint, '[2001:db8::1%250]:51820'),
        raw.replaceFirst(_endpoint, '192.0.2.1:${'9' * 64}'),
      ]) {
        expect(() => storedWireGuard(invalid), rejected);
        expect(() => wireGuardConfig(invalid), rejected);
      }
    },
  );
}
