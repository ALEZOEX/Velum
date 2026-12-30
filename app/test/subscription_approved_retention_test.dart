import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

String _feed(String domain) => jsonEncode([
  {
    'remarks': 'Shared',
    'outbounds': [
      {
        'tag': 'proxy',
        'protocol': 'vless',
        'settings': {
          'address': 'edge.invalid',
          'port': 443,
          'id': '00000000-0000-4000-8000-000000000001',
        },
        'streamSettings': {'network': 'tcp', 'security': 'tls'},
      },
      {'tag': 'direct', 'protocol': 'freedom'},
    ],
    'routing': {
      'rules': [
        {
          'type': 'field',
          'outboundTag': 'direct',
          'domain': ['domain:$domain'],
        },
        {'type': 'field', 'outboundTag': 'proxy', 'network': 'tcp,udp'},
      ],
    },
  },
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('shared server keeps each approved Android scope across full feed changes and restart', () async {
    final directory = await Directory.systemTemp.createTemp('velum-approved-');
    addTearDown(() => directory.delete(recursive: true));
    final requests = <Map<String, dynamic>>[];
    VelumClient open() {
      final client = VelumClient.android(
        directory: directory,
        request: (method, body) async {
          if (method == 'validateAppScope') return {'valid': true};
          if (method == 'connect') requests.add(body!);
          return {'state': 'disconnected', 'mode': 'tun', 'forgotten': true};
        },
      );
      addTearDown(() async {
        await client.shutdown();
        client.dispose();
      });
      return client;
    }

    var client = open();
    await client.initialize();
    final scopes = {'except': 'first.invalid', 'only': 'second.invalid'};
    final ids = <String, String>{};
    final identities = {
      for (final mode in scopes.keys)
        mode: {
          'org.example.$mode':
              '10203:${base64Encode(List.filled(32, mode.length))}',
        },
    };
    Subscription source(String mode) =>
        client.subscriptions.singleWhere((s) => s.id == ids[mode]);
    for (final entry in scopes.entries) {
      final mode = entry.key;
      final url = '$subscriptionTestUrl/$mode';
      await HttpOverrides.runZoned(
        () => client.importText(url, fullXray: true),
        createHttpClient: (_) =>
            ExpandedSubscriptionHttp('', _feed(entry.value), [], url: url),
      );
      ids[mode] = client.subscriptions.singleWhere((s) => s.url == url).id;
      await client.setSubscriptionRouting(source(mode), enabled: true);
      await client.setAndroidSourceApps(source(mode), mode, identities[mode]!);
    }
    await HttpOverrides.runZoned(
      () => client.updateSubscription(ids['except']!),
      createHttpClient: (_) => ExpandedSubscriptionHttp(
        '',
        _feed('new.invalid'),
        [],
        url: source('except').url,
      ),
    );
    await client.shutdown();
    client = open();
    await client.initialize();
    expect(client.profiles, hasLength(2));
    expect(client.profiles.map((p) => p.uri).toSet(), hasLength(1));
    expect(
      source('except').suggestedRouting!.rules.first['value'],
      'new.invalid',
    );
    for (final entry in scopes.entries) {
      final mode = entry.key;
      final rules = source(mode).approvedRouting!.rules;
      expect(rules.first['value'], entry.value);
      expect(rules.first['action'], 'direct');
      await client.select(
        client.profiles.indexWhere((p) => p.subscriptionId == ids[mode]),
      );
      await client.reconnect();
      expect(requests.last['androidAppScope'], {
        'mode': mode,
        'identities': identities[mode],
      });
      expect(
        requests.last['settings']['rules'],
        mode == 'only' ? rules.skip(1).toList() : rules,
      );
    }
    expect(requests, hasLength(2));
    expect(
      requests.first['profileSource'],
      isNot(requests.last['profileSource']),
    );
  });
}
