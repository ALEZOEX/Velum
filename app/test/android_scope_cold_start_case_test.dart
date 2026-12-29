import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final key in ['androidAppScope', 'AndroidAppScope']) {
    test('cold start never restores direct rules for only via $key', () async {
      final dir = await Directory.systemTemp.createTemp('velum-scope-case-');
      addTearDown(() => dir.delete(recursive: true));
      const tcp = {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'};
      const udp = {'type': 'protocol', 'value': 'udp', 'action': 'proxy'};
      final document = {
        'version': 2,
        'settings': {'autoConnect': true},
        'profiles': [
          {'uri': 'trojan://synthetic@node.invalid:443', 'subscriptionId': 'a'},
        ],
        'subscriptions': [
          {
            'id': 'a',
            'title': 'A',
            'url': 'https://feed.invalid/a',
            'approvedRouting': {
              'name': 'Xray',
              'routeMode': 'rules',
              'rules': [
                {'type': 'domain', 'value': 'direct.invalid', 'action': 'direct'},
                tcp,
                udp,
              ],
            },
            key: {
              'mode': 'only',
              'identities': {
                'org.example.game': '10203:${base64Encode(List.filled(32, 9))}',
              },
            },
          },
        ],
      };
      await File('${dir.path}/profiles.json').writeAsString(jsonEncode(document));
      final connections = <Map<String, dynamic>>[];
      final client = VelumClient.android(
        directory: dir,
        request: (method, body) async {
          if (method == 'connect') connections.add(body!);
          return {'state': 'disconnected', 'mode': 'tun'};
        },
      );
      addTearDown(() async {
        await client.shutdown();
        client.dispose();
      });
      await client.initialize();
      if (key == 'androidAppScope') {
        expect(connections.single['androidAppScope']['mode'], 'only');
        expect(connections.single['settings']['rules'], [tcp, udp]);
      } else {
        expect(connections, isEmpty);
        expect(client.profiles, isEmpty);
      }
    });
  }
}
