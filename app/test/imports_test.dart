import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

void main() {
  test('Keeps 188 subscription entries with two shared endpoint URIs', () {
    final lines = List.generate(
      188,
      (i) => 'trojan://fake@192.0.2.${1 + i % 2}:443?sni=front.test#Server-$i',
    );
    final payload = [...lines, lines.first].join('\r\n');
    for (final body in [payload, base64.encode(utf8.encode(payload))]) {
      final parsed = parseSubscriptionBody(body, subscriptionId: 'fixture');
      expect(parsed, hasLength(188));
      expect(parsed.map((p) => p.uri), lines);
      expect(parsed.map((p) => p.id).toSet(), hasLength(188));
    }
  });

  test('Keeps distinct TLS names, separate from Host and address', () {
    const root = 'trojan://synthetic@192.0.2.1:443?host=http.test&';
    final lines = List.generate(188, (i) => '${root}sni=front$i.test#Same');
    final profiles = parseSubscriptionBody(
      lines.join('\n'),
      subscriptionId: 'fixture',
    );
    expect(profiles, hasLength(188));
    expect(profiles.last.sni, 'front187.test');
    expect(profiles.last.uri, lines.last);
    for (final (query, expected) in [
      ('path=%2F', ''),
      ('sni=Front%2Etest&peer=fallback.test', 'Front.test'),
      ('SNI=&server_name=tls.test', 'tls.test'),
      ('serverName=&PEER=peer.test.', 'peer.test.'),
      ('peer=2001%3Adb8%3A%3A1', '2001:db8::1'),
      ('sni=one.test&serverName=two.test', ''),
      ('sni=one.test&sni=one.test', ''),
      ('sni=private%40hidden.test', ''),
      ('sni=private%0D%0Adata', ''),
      ('sni=bad.test%2Fsecret', ''),
    ]) {
      expect(parseProfile('$root$query').sni, expected, reason: query);
    }
    final vmess = base64.encode(
      utf8.encode(
        jsonEncode({
          'add': '192.0.2.1',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
          'host': 'http.test',
          'serverName': 'vmess.test',
        }),
      ),
    );
    expect(parseProfile('vmess://$vmess').sni, 'vmess.test');
  });

  test(
    'Normalizes deep links and unpadded Base64 without changing secrets',
    () {
      const uri =
          'trojan://pass%3Aword@proxy.example:443?sni=tls.example#Tokyo';
      final wrapped = 'incy://import/${Uri.encodeComponent(uri)}';
      expect(parseSubscriptionBody(wrapped).single.uri, uri);
      final encoded = base64Url
          .encode(utf8.encode('$uri\n$uri'))
          .replaceAll('=', '');
      expect(parseSubscriptionBody(encoded).length, 1);
    },
  );
  test('Imports VMess metadata and Shadowsocks legacy whole-link Base64', () {
    final vmess =
        'vmess://${base64.encode(utf8.encode(jsonEncode({'add': 'node.example', 'port': '443', 'id': '00000000-0000-4000-8000-000000000001', 'ps': 'VMess test'})))}';
    final profile = parseProfile(vmess);
    expect(profile.server, 'node.example');
    expect(profile.port, 443);
    final ss = parseProfile(
      'ss://${base64Url.encode(utf8.encode('aes-128-gcm:secret@node.example:8388')).replaceAll('=', '')}#SS',
    );
    expect(ss.server, 'node.example');
    expect(ss.port, 8388);
  });
  test('VMess URI survives mixed subscription, rename and export', () {
    const link =
        'vmess://00000000-0000-4000-8000-000000000001@[2001:db8::1]:443?type=ws&security=tls';
    final profiles = parseSubscriptionBody(
      '$link#One\nsocks5://example.org:8080',
    );
    expect(profiles, hasLength(2));
    final node = profiles.first;
    expect(node.server, '2001:db8::1');
    expect(node.port, 443);
    expect(node.name, 'One');
    final client = VelumClient();
    addTearDown(client.dispose);
    client.profiles.add(node.copyWith(name: 'Новый сервер'));
    final exported = parseProfile(client.exportProfile(0));
    expect(exported.name, 'Новый сервер');
    expect(exported.uri.split('#').first, link);
    expect(exported.id, node.id);
    expect(() => parseProfile('vmess://bad@host:443'), throwsFormatException);
  });

  test('Rejects command links, oversized imports and unsupported protocol', () {
    expect(() => parseSubscriptionBody('incy://toggle'), throwsFormatException);
    expect(
      () => parseSubscriptionBody('x' * (maxImportBytes + 1)),
      throwsFormatException,
    );
    expect(
      () => parseProfile('ftp://secret@node.example:21'),
      throwsFormatException,
    );
  });
}
