import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

// Synthetic profiles.json as written by v0.1.0-alpha.5 (e281350).
// Pin the old IDs and field names independently of today's serializers.
const _first = 'sub-5646202a7ee2142d';
const _second = 'sub-56461d2a7ee20f14';
const _shared =
    'trojan://synthetic@192.0.2.1:443?serverName=edge.invalid#Shared';
const _checked = '2026-10-12T10:20:30.000Z';
const _rules = [
  {'type': 'domain', 'value': 'ads.example.org', 'action': 'block'},
  {'type': 'domain', 'value': 'example.org', 'action': 'direct'},
  {'type': 'cidr', 'value': '192.0.2.0/24', 'action': 'proxy'},
];
const _other = {
  'name': 'Дом',
  'routeMode': 'rules',
  'rules': [
    {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
  ],
};
const _feeds = {'Дом': 'https://routes.invalid/home'};

Map<String, dynamic> _alpha5Document() {
  const raw =
      '{"add":"192.0.2.2","port":"8443",'
      '"id":"00000000-0000-4000-8000-000000000001","net":"ws",'
      '"host":"cdn.invalid","tls":"tls","sni":"front.invalid","ps":"Manual"}';
  return {
    'version': 2,
    'profiles': [
      {
        'uri': 'vmess://${base64.encode(utf8.encode(raw))}',
        'name': 'Manual',
        'id': '7c62d4e8b3e01a2e',
        'subscriptionId': null,
        'favorite': false,
        'latencyMs': null,
        'lastChecked': null,
        'customName': false,
      },
      for (final (sub, id) in const [
        (_first, '19f44948f942b88f'),
        (_second, 'b14899c34442d47c'),
      ])
        {
          'uri': _shared,
          'name': sub == _first ? 'Shared' : 'Избранный',
          'id': id,
          'subscriptionId': sub,
          'favorite': sub == _second,
          'latencyMs': sub == _second ? 42 : null,
          'lastChecked': sub == _second ? _checked : null,
          'customName': sub == _second,
        },
    ],
    'subscriptions': [
      for (final (id, name) in const [(_first, 'a'), (_second, 'b')])
        {
          'id': id,
          'url': 'https://sub.invalid/$name',
          'title': 'Провайдер $name',
          'userAgent': 'Velum/0.2',
          'autoUpdate': false,
          'intervalMinutes': 120,
          'lastUpdated': _checked,
          'upload': 200,
          'download': 300,
          'total': 1000000,
          'expires': null,
          'error': '',
          'importFormat': 'encodedLinks',
          'importSummary': 'Импортировано 1 из 1. Пропущено дублей 0.',
          'supportUrl': null,
          'webpageUrl': null,
          'announceText': 'Заголовок $name',
        },
    ],
    'selected': 2,
    'exclusions': 'local.invalid',
    'settings': {
      'theme': 'dark',
      'mode': 'tun',
      'routeMode': 'rules',
      'routeProfile': 'Работа',
      'rules': _rules,
      'routeProfiles': [_other],
      'routeFeeds': _feeds,
    },
  };
}

void main() {
  test('alpha.5 keeps subscription identities, SNI and routing across a save and restart', () async {
    final dir = await Directory.systemTemp.createTemp('velum-alpha5-');
    addTearDown(() => dir.delete(recursive: true));
    final store = File('${dir.path}/profiles.json');
    final original = _alpha5Document();
    await store.writeAsString(jsonEncode(original));

    for (final theme in ['dark', 'light']) {
      final client = VelumClient.android(
        directory: dir,
        request: (_, _) async => {'state': 'disconnected'},
      );
      try {
        await client.initialize();
        expect(client.message, isEmpty);
        expect(client.settings['theme'], theme);
        expect(client.exclusions, 'local.invalid');
        expect(client.profiles.map((p) => p.sni), [
          'front.invalid',
          'edge.invalid',
          'edge.invalid',
        ]);
        expect(client.profiles.first.subscriptionId, isNull);
        expect(client.profiles.first.server, '192.0.2.2');
        expect(client.profiles.first.port, 8443);
        expect(client.subscriptions.map((sub) => sub.id), [_first, _second]);
        final chosen = client.profiles[client.selected];
        expect(chosen.id, 'b14899c34442d47c');
        expect(chosen.subscriptionId, client.subscriptions.last.id);
        expect(
          client.filteredProfiles(subscriptionId: _second).single,
          same(chosen),
        );
        expect(chosen.customName, isTrue);
        expect(chosen.name, 'Избранный');
        expect(chosen.favorite, isTrue);
        expect(chosen.latencyMs, 42);
        expect(chosen.lastChecked, DateTime.parse(_checked));
        final routes = RoutingProfiles.read(client.settings, android: true);
        expect(routes.active.name, 'Работа');
        expect(routes.active.mode, 'rules');
        expect(routes.active.rules, _rules);
        expect(routes.others.single.toJson(), _other);
        expect(client.routeFeeds, _feeds);
        if (theme == 'dark') await client.saveSettings({'theme': 'light'});
      } finally {
        await client.shutdown();
        client.dispose();
      }
    }
    final saved = jsonDecode(await store.readAsString());
    expect(saved['profiles'], original['profiles']);
    expect(saved['subscriptions'], original['subscriptions']);
  });
}
