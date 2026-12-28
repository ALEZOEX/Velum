import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dataset.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';

String _link(int i) =>
    'vless://$_uuid@edge.invalid:443?sni=front-$i.invalid'
    '&security=tls&type=tcp&encryption=none#Primary-$i';

String _expanded() => jsonEncode([
  for (var i = 187; i >= 0; i--)
    {
      'remarks': i < 4 ? 'Primary-$i' : 'Secondary-$i',
      'outbounds': [
        {
          'tag': 'proxy',
          'protocol': 'vless',
          'settings': {'address': 'edge.invalid', 'port': 443, 'id': _uuid},
          'streamSettings': {
            'network': 'tcp',
            'security': 'tls',
            'tlsSettings': {'serverName': 'front-$i.invalid'},
          },
        },
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
      'routing': {
        'domainStrategy': 'AsIs',
        'rules': [
          {
            'type': 'field',
            'outboundTag': 'direct',
            'ip': ['geoip:ru'],
          },
          {'type': 'field', 'outboundTag': 'proxy', 'network': 'tcp,udp'},
        ],
      },
    },
]);

void main() {
  test('desktop alpha.5 manual refresh discovers Xray and scopes consent across restart', () async {
    final path = await Directory.systemTemp.createTemp(
      'velum-desktop-upgrade-',
    );
    addTearDown(() => path.delete(recursive: true));
    final links = List.generate(4, _link);
    // The old store predates discovery flags. Another subscription shares
    // the selected endpoint but must keep its own identity and policy.
    await File('${path.path}/profiles.json').writeAsString(
      jsonEncode({
        'version': 2,
        'subscriptions': [
          {
            'id': 'saved',
            'url': subscriptionTestUrl,
            'title': 'Мои серверы',
            'lastUpdated': '2026-01-01T00:00:00Z',
            'importFormat': 'encodedLinks',
          },
          {'id': 'other', 'url': 'https://other.invalid/sub', 'title': 'Other'},
        ],
        'profiles': [
          for (var i = 0; i < 4; i++)
            {
              'id': 'old-$i',
              'uri': links[i],
              'subscriptionId': 'saved',
              'favorite': i == 1,
              if (i == 1) 'name': 'Мой быстрый',
              if (i == 1) 'customName': true,
            },
          {'id': 'duplicate', 'uri': links[2], 'subscriptionId': 'other'},
        ],
        'selected': 2,
      }),
    );

    final reads = <String>[];
    final installs = <String>[];
    final installRequested = Completer<void>();
    final allowInstall = Completer<void>();
    Future<Map<String, dynamic>> daemon(
      String method,
      Map<String, dynamic>? body,
    ) async {
      if (method == 'geodata') {
        if (body != null) {
          installs.add(body['id'] as String);
          if (!installRequested.isCompleted) installRequested.complete();
          await allowInstall.future;
        }
        return {
          'entries': [
            {
              'id': 'geoip:ru',
              'count': 4,
              'size': 6,
              'version': GeoRevision.standard.version,
              'sha256': 'a' * 64,
              'installed': allowInstall.isCompleted,
            },
          ],
        };
      }
      expect(method, 'status');
      return {
        'state': 'disconnected',
        'profileSourceSupported': true,
        'activeRuleDigest': '',
        'connectionPending': false,
      };
    }

    final compact = base64.encode(utf8.encode(links.join('\n')));
    final expanded = _expanded();
    late String selectedId, favoriteId;
    await HttpOverrides.runZoned(
      () async {
        for (final stage in ['refresh', 'approve', 'restart']) {
          final client = VelumClient(
            directory: path,
            daemonRequest: daemon,
            proxyManager: UnsupportedSystemProxyManager(
              configDirectory: path,
              reason: 'Isolated test',
            ),
          );
          try {
            await client.initialize();
            Subscription source() =>
                client.subscriptions.singleWhere((s) => s.id == 'saved');
            if (stage == 'refresh') {
              expect(reads, isEmpty);
              expect(client.profiles.take(4).map((p) => p.uri), links);
              expect(client.profiles[client.selected].id, 'old-2');
              expect(
                client.profiles.singleWhere((p) => p.favorite).id,
                'old-1',
              );
              expect(source().fullXray, isFalse);
              expect(installs, isEmpty);
              await client.updateSubscription('saved');

              // Refresh must enqueue the install before any routing review.
              expect(client.preparingSubscriptionGeo('saved'), isTrue);
              final finished = Completer<void>();
              void onChange() {
                if (!client.preparingSubscriptionGeo('saved') &&
                    !finished.isCompleted) {
                  finished.complete();
                }
              }

              client.addListener(onChange);
              try {
                await Future.any([installRequested.future, finished.future]);
                expect(installs, ['geoip:ru']);
                expect(source().approvedRouting, isNull);
                expect(client.preparingSubscriptionGeo('saved'), isTrue);
                allowInstall.complete();
                await finished.future;
                expect(client.subscriptionGeoError('saved'), isEmpty);
                expect(
                  client.datasets
                      .singleWhere((e) => e.id == 'geoip:ru')
                      .installed,
                  isTrue,
                );
              } finally {
                client.removeListener(onChange);
              }
            }
            expect(source().title, 'Мои серверы');
            expect(source().fullXray, isTrue);
            final rows = client.profiles.where(
              (p) => p.subscriptionId == 'saved',
            );
            expect(rows, hasLength(188));
            expect(rows.map((p) => p.sni).toSet(), {
              for (var i = 0; i < 188; i++) 'front-$i.invalid',
            });
            expect(
              rows.singleWhere((p) => p.name == 'Secondary-187').sni,
              'front-187.invalid',
            );
            final selected = client.profiles[client.selected];
            expect(selected.subscriptionId, 'saved');
            expect(selected.name, 'Primary-2');
            expect(selected.sni, 'front-2.invalid');
            final favorite = client.profiles.singleWhere((p) => p.favorite);
            expect(favorite.subscriptionId, 'saved');
            expect(favorite.name, 'Мой быстрый');
            expect(favorite.customName, isTrue);
            expect(favorite.sni, 'front-1.invalid');
            // Conversion reorders URI parameters. A changed literal URI
            // gets a fresh ID, then that ID must survive both restarts.
            if (stage == 'refresh') {
              expect(selected.uri, isNot(links[2]));
              expect(selected.id, isNot('old-2'));
              expect(favorite.uri, isNot(links[1]));
              expect(favorite.id, isNot('old-1'));
              selectedId = selected.id;
              favoriteId = favorite.id;
              expect(selectedId, isNot(favoriteId));
            } else {
              expect(selected.id, selectedId);
              expect(favorite.id, favoriteId);
            }
            final other = client.profiles.singleWhere(
              (p) => p.subscriptionId == 'other',
            );
            expect(other.id, 'duplicate');
            expect(other.uri, links[2]);
            expect(source().suggestedRouting?.rules, [
              {'action': 'direct', 'type': 'geoip', 'value': 'ru'},
              {'action': 'proxy', 'type': 'protocol', 'value': 'tcp'},
              {'action': 'proxy', 'type': 'protocol', 'value': 'udp'},
            ]);
            if (stage != 'restart') expect(source().approvedRouting, isNull);
            expect(installs, ['geoip:ru']);
            if (stage == 'approve') {
              await client.setSubscriptionRouting(source(), enabled: true);
            }
            if (stage != 'refresh') {
              expect(
                source().approvedRouting?.rules,
                source().suggestedRouting!.rules,
              );
            }
            expect(
              client.subscriptions
                  .singleWhere((s) => s.id == 'other')
                  .approvedRouting,
              isNull,
            );
            expect(client.settings['routeMode'], 'global');
          } finally {
            if (!allowInstall.isCompleted) allowInstall.complete();
            await client.shutdown();
            client.dispose();
          }
        }
      },
      createHttpClient: (_) =>
          ExpandedSubscriptionHttp(compact, expanded, reads),
    );
    expect(reads, ['compact', 'full']);
    expect(installs, ['geoip:ru']);
  });
}
