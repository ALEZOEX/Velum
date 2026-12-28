import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dataset.dart';
import 'package:velum/xray_subscription.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

typedef _Json = Map<String, dynamic>;

const _id = '00000000-0000-4000-8000-000000000001';
const _key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _rules = [
  {'action': 'proxy', 'type': 'domain', 'value': 'game.example.ru'},
  {'action': 'direct', 'type': 'geoip', 'value': 'ru'},
  {'action': 'proxy', 'type': 'protocol', 'value': 'tcp'},
  {'action': 'proxy', 'type': 'protocol', 'value': 'udp'},
];
// SHA-256 of compact velum-rules-v1 JSON for the standard Geo revision
// and the ordered action/type/value triples above, independent of the client.
const _digest =
    '828124d755e9cf9e1c2bbca7187808f4b6e18a2c09f00815b1327e44d969cbce';

String _label(int i) => i < 4 ? 'Primary-$i' : 'Secondary-$i';

String _compact() {
  final links = List.generate(4, (i) {
    final transport = i.isEven
        ? 'type=tcp&security=reality&flow=xtls-rprx-vision&fp=chrome&pbk=$_key'
        : 'type=xhttp&security=tls&path=/edge/$i';
    return 'vless://$_id@edge$i.invalid:443?encryption=none&sni=s$i.invalid&'
        '$transport#${_label(i)}';
  });
  return base64.encode(utf8.encode(links.join('\n')));
}

_Json _node(int i, String tag) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': 'edge$i.invalid',
    'port': 443,
    'id': _id,
    if (i.isEven) 'flow': 'xtls-rprx-vision',
  },
  'streamSettings': i.isEven
      ? {
          'network': 'tcp',
          'security': 'reality',
          'realitySettings': {
            'serverName': 's$i.invalid',
            'publicKey': _key,
            'fingerprint': 'chrome',
          },
        }
      : {
          'network': 'xhttp',
          'security': 'tls',
          'tlsSettings': {'serverName': 's$i.invalid'},
          'xhttpSettings': {'path': '/edge/$i'},
        },
};

String _full({bool extraDirect = false}) {
  _Json row(int? index) {
    final proxy = index == null
        ? {'balancerTag': 'auto'}
        : {'outboundTag': 'proxy'};
    return {
      'remarks': index == null ? 'Auto' : _label(index),
      'inbounds': [
        {'listen': '127.0.0.1', 'port': 1080, 'protocol': 'socks'},
      ],
      'outbounds': [
        if (index == null)
          for (var i = 0; i < 193; i++) _node(i, 'node-$i')
        else
          _node(index, 'proxy'),
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
      'routing': {
        'domainStrategy': 'AsIs',
        if (index == null)
          'balancers': [
            {
              'tag': 'auto',
              'selector': ['node-'],
              'strategy': {'type': 'leastPing'},
            },
          ],
        'rules': [
          {
            'type': 'field',
            ...proxy,
            'domain': ['domain:game.example.ru'],
          },
          if (extraDirect)
            {
              'type': 'field',
              'outboundTag': 'direct',
              'domain': ['domain:new.invalid'],
            },
          {
            'type': 'field',
            'outboundTag': 'direct',
            'ip': ['geoip:ru'],
          },
          {'type': 'field', ...proxy, 'network': 'tcp,udp'},
        ],
      },
    };
  }

  return jsonEncode([row(null), for (var i = 0; i < 193; i++) row(i)]);
}

class _Daemon {
  final installs = <_Json>[];
  final connects = <_Json>[];
  _Json? active;

  Future<_Json> request(String method, _Json? body) async {
    switch (method) {
      case 'geodata':
        if (body != null) installs.add(body);
        return {
          'entries': [
            {
              'id': 'geoip:ru',
              'count': 4,
              'size': 6,
              'version': GeoRevision.standard.version,
              'sha256': 'a' * 64,
              'installed': installs.isNotEmpty,
            },
          ],
        };
      case 'connect':
        connects.add(body!);
        active = body;
      case 'disconnect':
        active = null;
      case 'status':
        break;
      default:
        throw StateError(method);
    }
    return {
      'state': active == null ? 'disconnected' : 'running',
      'mode': 'proxy',
      'profileSourceSupported': true,
      'connectionPending': false,
      'activeRuleDigest': active?['settings']['routeMode'] == 'rules'
          ? _digest
          : '',
      if (active case final session?) ...{
        'activeProfile': Profile(session['uri'] as String, '').fingerprint,
        'activeSource': session['profileSource'],
      },
    };
  }
}

void _expectServers(VelumClient client) {
  final feed = client.subscriptions.single;
  expect(feed.fullXray, isTrue);
  expect(feed.url, subscriptionTestUrl);
  expect(client.profiles, hasLength(193));
  expect(
    feed.autoTransports,
    client.profiles.map((p) => subscriptionTransportDigest(p.uri)).toSet(),
  );
  expect(feed.autoTransports, hasLength(193));
  for (final (i, profile) in client.profiles.indexed) {
    expect(profile.subscriptionId, feed.id);
    expect(profile.name, _label(i));
    expect(profile.sni, 's$i.invalid');
    final params = Uri.parse(profile.uri).queryParameters;
    expect(params['type'], i.isEven ? 'tcp' : 'xhttp');
    expect(params['security'], i.isEven ? 'reality' : 'tls');
    expect(
      i.isEven ? params['flow'] : params['path'],
      i.isEven ? 'xtls-rprx-vision' : '/edge/$i',
    );
  }
}

void main() {
  test('desktop expands 4 links to Auto + 193 servers and keeps only approved routes', () async {
    final path = await Directory.systemTemp.createTemp('velum-full-feed-');
    addTearDown(() => path.delete(recursive: true));
    final daemon = _Daemon();
    Future<VelumClient> open() async {
      final client = VelumClient(
        directory: path,
        daemonRequest: daemon.request,
        proxyManager: UnsupportedSystemProxyManager(
          configDirectory: path,
          reason: 'Isolated test',
        ),
      );
      addTearDown(() async {
        await client.shutdown();
        client.dispose();
      });
      await client.initialize();
      return client;
    }

    var client = await open();
    Subscription source() => client.subscriptions.single;
    final reads = <String>[];
    var full = _full();
    Future<void> fetch(Future<void> Function() task) => HttpOverrides.runZoned(
      task,
      createHttpClient: (_) =>
          ExpandedSubscriptionHttp(_compact(), full, reads),
    );
    await fetch(() => client.importText(subscriptionTestUrl));
    expect(reads, ['compact', 'full']);
    _expectServers(client);
    expect(source().suggestedRouting?.rules, _rules);
    expect(
      client.preparingSubscriptionGeo(source().id) ||
          daemon.installs.isNotEmpty,
      isTrue,
    );
    await client.prepareSubscriptionGeo(source());
    const installs = [
      {'id': 'geoip:ru'},
    ];
    expect(daemon.installs, installs);
    expect(client.subscriptionGeoError(source().id), isEmpty);
    expect(source().approvedRouting, isNull);
    expect(daemon.connects, isEmpty);
    await client.reconnect();
    expect(client.running, isTrue, reason: client.message);
    expect(daemon.connects.single['settings']['routeMode'], 'global');
    expect(daemon.connects.single['settings']['rules'], isEmpty);
    expect(client.usingSubscriptionRouting, isFalse);
    await client.disconnect();

    void checkActive() {
      expect(source().approvedRouting?.rules, _rules);
      expect(client.settings['routeMode'], 'global');
      expect(client.usingSubscriptionRouting, isTrue, reason: client.message);
      expect(client.status['activeRuleDigest'], _digest);
      final body = daemon.connects.last;
      expect(body['settings']['routeMode'], 'rules');
      expect(body['settings']['rules'], _rules);
      expect(body['exclusions'], isEmpty);
      expect(body['uri'], client.profiles[client.selected].uri);
      expect(client.isActiveSubscription(source().id), isTrue);
    }

    await client.setSubscriptionRouting(source(), enabled: true);
    await client.reconnect();
    expect(daemon.connects, hasLength(2));
    checkActive();
    await client.shutdown();
    client = await open();
    _expectServers(client);
    checkActive();

    full = _full(extraDirect: true);
    await fetch(() => client.updateSubscription(source().id));
    expect(reads, ['compact', 'full', 'full']);
    await client.prepareSubscriptionGeo(source());
    expect(source().suggestedRouting?.rules, [
      _rules.first,
      {'action': 'direct', 'type': 'domain', 'value': 'new.invalid'},
      ..._rules.skip(1),
    ]);
    checkActive();
    await client.reconnect();
    expect(daemon.connects, hasLength(3));
    checkActive();
    expect(daemon.installs, installs);
  });
}
