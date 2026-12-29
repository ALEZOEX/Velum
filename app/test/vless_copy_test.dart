import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/vless_copy.dart';

const _server =
    'vless://11111111-2222-4333-8444-555555555555@edge.invalid:443/';
Profile _source(String query) =>
    parseProfile('$_server?$query#North', subscriptionId: 'fixture');

void main() {
  test('XHTTP Reality preserves credentials, Host, path and raw escaping', () {
    const transport =
        'type=xhttp&security=reality&host=http.invalid'
        '&path=%2fa%2Fb%3Ftest%3D%252F%26key%3D1+2&mode=stream-up'
        '&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=aa00&fp=chrome';
    final source = _source(
      '$transport&server%4Eame=old.invalid&peer=fallback.invalid',
    );
    final draft = VlessCopy.fromSubscription(source)!;
    expect(draft.sni, 'old.invalid');
    final copy = draft.build(
      address: '[2001:db8::2]',
      port: '8443',
      sni: 'new.invalid',
    );
    final parsed = Uri.parse(copy.uri);
    expect(parsed.userInfo == Uri.parse(source.uri).userInfo, isTrue);
    expect(copy.server, '2001:db8::2');
    expect(copy.port, 8443);
    expect(copy.name, 'Личная копия · [2001:db8::2]:8443');
    expect(copy.sni, 'new.invalid');
    expect(copy.uri.contains('/?$transport&sni=new.invalid#'), isTrue);
    expect(copy.subscriptionId, isNull);
    expect(source.sni, 'old.invalid');
    expect(copy.id, isNot(source.id));
  });

  test(
    'changing a TLS endpoint keeps the implicit identity and Vision flow',
    () {
      final source = _source('security=tls&flow=xtls-rprx-vision&alpn=h2');
      final draft = VlessCopy.fromSubscription(source)!;
      expect(draft.sni, source.server);
      final copy = draft.build(
        address: '192.0.2.1',
        port: '65535',
        sni: draft.sni,
      );
      expect(copy.sni, source.server);
      expect(Uri.parse(copy.uri).queryParameters, {
        'security': 'tls',
        'flow': 'xtls-rprx-vision',
        'alpn': 'h2',
        'sni': source.server,
      });
    },
  );

  test('unsupported, ambiguous and insecure profiles have no editor', () {
    for (final query in [
      'security=none',
      'security=tls&type=grpc',
      'security=tls&type=tcp&type=xhttp',
      'security=tls&sni=front.invalid&server_name=other.invalid',
      'security=tls&sni=fromMitm',
      'security=tls&allowInsecure=1',
      'security=tls&bad%=1',
      'security=tls&sni=front.invalid&peer=bad%20name',
      'security=reality&type=xhttp',
    ]) {
      expect(VlessCopy.fromSubscription(_source(query)), isNull);
    }
    expect(
      VlessCopy.fromSubscription(parseProfile('$_server?security=tls')),
      isNull,
    );
    expect(
      VlessCopy.fromSubscription(
        parseProfile(
          'trojan://synthetic@edge.invalid:443?security=tls',
          subscriptionId: 'fixture',
        ),
      ),
      isNull,
    );
  });

  test(
    'invalid input cannot inject query parameters or import additional rows',
    () {
      final draft = VlessCopy.fromSubscription(_source('security=tls'))!;
      for (final (host, port, sni) in [
        ('example.invalid:443', '443', draft.sni),
        ('edge.invalid?security=none', '443', draft.sni),
        ('user@other.invalid', '443', draft.sni),
        ('fe80::1%25eth0', '443', draft.sni),
        (draft.address, '0', draft.sni),
        (draft.address, '0x1bb', draft.sni),
        (draft.address, '65536', draft.sni),
        (draft.address, '443', ''),
        (draft.address, '443', 'fromMitm'),
        (draft.address, '443', 'sni.invalid&allowInsecure=1'),
        (draft.address, '443', 'sni.invalid\nvless://another'),
      ]) {
        expect(
          () => draft.build(address: host, port: port, sni: sni),
          throwsA(
            isA<FormatException>().having((e) => e.source, 'source', isNull),
          ),
        );
      }
    },
  );

  test('standard import deduplicates personal copies separately from the subscription', () async {
    final directory = await Directory.systemTemp.createTemp(
      'velum-server-copy-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        expect(method, 'forgetSource');
        expect(body!['source'], matches(RegExp(r'^[a-f0-9]{16}$')));
        return {'forgotten': true};
      },
    )..state = 'running';
    addTearDown(client.dispose);
    final source = _source('security=tls&peer=front.invalid&type=splithttp');
    client.profiles.add(source);
    client.subscriptions.add(
      const Subscription(
        id: 'fixture',
        url: 'https://feed.invalid',
        title: 'North',
      ),
    );
    final draft = VlessCopy.fromSubscription(source)!;
    final copy = draft.build(
      address: draft.address,
      port: draft.port.toString(),
      sni: draft.sni,
    );
    expect(profileIdentity(copy.uri) == profileIdentity(source.uri), isTrue);
    await client.importText(copy.uri);
    await client.importText(copy.uri);
    expect(client.profiles, hasLength(2));
    expect(client.profiles[client.selected], same(source));
    expect(client.running, isTrue);
    // Saving a personal copy must not detach the source of a live tunnel.
    await expectLater(
      client.removeSubscription('fixture'),
      throwsA(isA<FormatException>().having(
        (error) => error.message,
        'message',
        'Сначала отключите VPN.',
      )),
    );
    expect(client.profiles, hasLength(2));
    expect(client.subscriptions.single.id, 'fixture');
    expect(client.running, isTrue);
    client.state = 'disconnected';
    await client.removeSubscription('fixture');
    expect(client.subscriptions, isEmpty);
    expect(client.profiles.single.id, copy.id);
    expect(client.profiles.single.subscriptionId, isNull);
  });
}
