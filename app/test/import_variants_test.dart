import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';

class _NoNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('subscription requested');
}

String _vmess(String sni) {
  final json = jsonEncode({
    'add': '192.0.2.1',
    'port': '443',
    'id': '00000000-0000-4000-8000-000000000001',
    'net': 'ws',
    'host': 'cdn.invalid',
    'tls': 'tls',
    'serverName': sni,
    'ps': 'Provider label',
  });
  return 'vmess://${base64Url.encode(utf8.encode(json)).replaceAll('=', '')}';
}

void main() {
  test('Keeps 188 VMess labels and TLS names in plain and Base64 lists', () {
    final lines = List.generate(
      188,
      (i) => '${_vmess('front${i ~/ 2}.invalid')}#Server%20$i',
    );
    final body = [...lines, lines.first].join('\r\n');
    for (final payload in [body, base64.encode(utf8.encode(body))]) {
      final result = parseSubscription(payload, subscriptionId: 'fixture');
      expect(result.received, 189);
      expect(result.profiles.map((p) => p.uri), lines);
      expect(result.profiles.map((p) => p.id).toSet(), hasLength(188));
      for (final (i, profile) in result.profiles.indexed) {
        expect(profile.name, 'Server $i');
        expect(profile.server, '192.0.2.1');
        expect(profile.port, 443);
        expect(profile.sni, 'front${i ~/ 2}.invalid');
      }
    }
  });

  test('VMess uses ps as fallback and exports an edited name with SNI', () {
    final link = _vmess('front.invalid');
    expect(parseProfile(link).name, 'Provider label');
    expect(parseProfile('$link#').name, 'Provider label');
    final client = VelumClient();
    addTearDown(client.dispose);
    final profile = parseProfile('$link#Provider%20override');
    client.profiles.add(profile.copyWith(name: 'Пример'));
    final exported = parseProfile(client.exportProfile(0));
    expect(exported.name, 'Пример');
    expect(exported.sni, 'front.invalid');
    expect(exported.server, profile.server);
    expect(exported.port, profile.port);
  });

  test('Manual VMess identity preserves case-sensitive Base64', () {
    String link(String sni) {
      final json = jsonEncode({
        'add': '192.0.2.1',
        'port': 443,
        'id': '00000000-0000-4000-8000-000000000001',
        'tls': 'tls',
        'sni': sni,
      });
      return 'vmess://${base64.encode(utf8.encode(json))}';
    }

    final first = link('xxG.invalid');
    final second = link('xxa.invalid');
    expect(first.toLowerCase(), second.toLowerCase());
    final profiles = parseSubscriptionBody(
      '$first#One\n$second#Two\n$first#Alias',
    );
    expect(profiles.map((p) => p.sni), ['xxG.invalid', 'xxa.invalid']);
    expect(profiles.map((p) => p.id).toSet(), hasLength(2));
  });

  test('An @ in the label is not a Shadowsocks credential separator', () {
    const body = 'aes-128-gcm:synthetic@node.invalid:8388';
    final legacy = base64.encode(utf8.encode(body));
    final profile = parseProfile('ss://$legacy#Lab%20@East');
    expect(profile.uri, 'ss://$body#Lab%20@East');
    expect(profile.name, 'Lab @East');
    expect(profile.port, 8388);
  });

  test(
    'One old VMess row cannot block local access to other profiles',
    () async {
      const json =
          '{"add":"node.invalid","port":443,"id":"synthetic",'
          '"sni":"one.invalid","sni":"two.invalid"}';
      final old = 'vmess://${base64.encode(utf8.encode(json))}';
      final directory = await Directory.systemTemp.createTemp('velum-vmess-');
      addTearDown(() => directory.delete(recursive: true));
      final client = VelumClient.android(
        directory: directory,
        request: (_, _) async => {'state': 'disconnected'},
      );
      addTearDown(client.dispose);
      final store = File('${directory.path}/profiles.json');
      await store.writeAsString(
        jsonEncode({
          'version': 2,
          'profiles': [
            {'uri': old, 'name': 'Old'},
            {'uri': 'trojan://synthetic@192.0.2.1:443#Other'},
          ],
        }),
      );
      await client.initialize();
      expect(client.profiles.map((p) => p.name), ['Old', 'Other']);
      expect(client.profiles.first.uri, old);
      expect(client.profiles.first.sni, isEmpty);
      expect(() => client.exportProfile(0), throwsFormatException);
      expect(() => parseProfile(old), throwsFormatException);
      await expectLater(
        client.restoreBackup(client.exportBackup()),
        throwsFormatException,
      );
    },
  );

  test('Explicit web proxy ports survive local import, save and export', () async {
    final directory = await Directory.systemTemp.createTemp('velum-ports-');
    addTearDown(() => directory.delete(recursive: true));
    final client = VelumClient(directory: directory);
    addTearDown(client.dispose);
    const links = [
      'http://node.invalid:80#Proxy',
      'https://[2001:db8::1]:443?sni=front.invalid#Secure',
    ];
    await HttpOverrides.runWithHttpOverrides(() async {
      for (final link in links) {
        await client.importText(link);
      }
      await client.importText(
        'https://node.invalid:443/\u2028trojan://synthetic@192.0.2.1:443#Other',
      );
      for (final source in [
        'https://node.invalid#Label',
        'https://node.invalid/feed:443#Label',
        'https://node.invalid?redirect=:443#Label',
        'https://node.invalid:443/feed#Label',
      ]) {
        await expectLater(
          client.importText(source),
          throwsA(isA<SocketException>()),
        );
      }
    }, _NoNetwork());
    expect(client.profiles.map((p) => p.port), [80, 443, 443, 443]);
    expect(client.profiles[1].sni, 'front.invalid');
    expect(client.profiles.last.name, 'Other');
    for (final (i, link) in links.indexed) {
      expect(client.exportProfile(i), link);
      expect(
        parseProfile(client.exportProfile(i)).port,
        client.profiles[i].port,
      );
    }
    expect(
      () => parseProfile('https://node.invalid#Label'),
      throwsFormatException,
    );
  });

  test('Unicode line separators cannot hide entries inside labels', () {
    const first = 'trojan://synthetic@192.0.2.1:443?sni=one.invalid#One';
    const second = 'trojan://synthetic@192.0.2.1:443?sni=two.invalid#Two';
    for (final separator in ['\u0085', '\u2028', '\u2029']) {
      final profiles = parseSubscriptionBody('$first$separator$second');
      expect(profiles.map((p) => p.sni), ['one.invalid', 'two.invalid']);
      expect(profiles.map((p) => p.name), ['One', 'Two']);
    }
    expect(
      () => parseSubscriptionBody(List.filled(501, first).join('\u2028')),
      throwsFormatException,
    );
  });

  test('Rejects malformed rows atomically without exposing input', () {
    const good = 'trojan://synthetic@192.0.2.1:443#One';
    String legacy(String extra) {
      final json = '{"add":"node.invalid","port":443,"id":"synthetic",$extra}';
      return 'vmess://${base64.encode(utf8.encode(json))}#Name';
    }

    for (final payload in [
      'happ://add/synthetic%zz',
      'vmess://synthetic#Bad',
      legacy('"sni":"one.invalid","sni":"two.invalid"'),
      legacy('"allowInsecure":true'),
      'https://node.invalid:443?allowInsecure=1#synthetic',
      'https://node.invalid:443?sni=one.invalid&sni=two.invalid#synthetic',
      '$good\u2028happ://toggle/synthetic',
      '$good\n<html>synthetic</html>',
      '$good\nrouting: synthetic',
      base64.encode(utf8.encode('$good\nvmess://synthetic#Bad')),
    ]) {
      expect(
        () => parseSubscription(payload, subscriptionId: 'fixture'),
        throwsA(
          isA<FormatException>()
              .having((e) => e.source, 'source', isNull)
              .having(
                (e) => e.message,
                'message',
                isNot(contains('synthetic')),
              ),
        ),
      );
    }
  });
}
