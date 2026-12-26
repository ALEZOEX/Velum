import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_vpn.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android switches VLESS links differing only in SNI or Host', () async {
    const prefix =
        'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443?';
    const reality =
        'security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=abcd';
    final links = [
      for (final security in [reality, 'security=tls']) ...[
        for (final name in ['a', 'b'])
          '${prefix}type=tcp&flow=xtls-rprx-vision&$security&sni=$name.invalid#Edge',
        for (final (name, host) in [('a', 'one'), ('b', 'one'), ('b', 'two')])
          '${prefix}type=xhttp&$security&sni=$name.invalid&host=$host.invalid&path=%2Fedge#Edge',
      ],
    ];

    final directory = await Directory.systemTemp.createTemp('velum-vless-');
    addTearDown(() => directory.delete(recursive: true));
    const channel = MethodChannel('app.velum/vpn');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final sent = <String>[];
    var status = {'state': 'disconnected'};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'directory') return directory.path;
      if (call.method == 'status') return jsonEncode(status);
      if (call.method != 'connect') throw MissingPluginException();
      sent.add(jsonDecode(call.arguments as String)['uri'] as String);
      return jsonEncode(status);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final client = await createAndroidClient();
    addTearDown(() async {
      await client.shutdown();
      client.dispose();
    });
    await client.initialize();
    await client.importText(links.join('\n'));
    expect(client.profiles.map((p) => p.uri), links);
    expect(
      client.profiles.map((p) => p.fingerprint).toSet(),
      hasLength(links.length),
    );

    await client.select(0);
    for (var i = 0; i < links.length; i++) {
      status = {
        'state': 'running',
        'mode': 'tun',
        'activeProfile': client.profiles[i].fingerprint,
      };
      if (i == 0) {
        await client.reconnect();
      } else {
        await client.activateProfile(i);
      }
      expect(sent, links.take(i + 1));
      expect(client.running, isTrue);
      expect(client.selected, i);
      expect(client.activeProfileMismatch, isFalse);
    }
  });
}
