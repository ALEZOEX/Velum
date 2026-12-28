import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';
import 'package:velum/subscription_routing.dart';

const _server = Profile(
  'socks5://example.invalid:443',
  'Server',
  id: '1',
  subscriptionId: 'a',
);
const _approved = RouteProfile('Xray', 'rules', [
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);

void main() {
  if (!Platform.isLinux && !Platform.isWindows) return;
  for (final mode in [SourceAppMode.direct, SourceAppMode.only]) {
    testWidgets('active ${mode.name} session discloses direct traffic', (
      tester,
    ) async {
      final apps = SourceAppPolicy(mode, [
        Platform.isWindows ? 'Game.exe' : '/opt/game',
      ]);
      final effective = effectiveSourceRouting(_approved, apps);
      expect(effective.rules.any((r) => r['action'] == 'direct'), isTrue);
      final client = VelumClient(directory: Directory('unused'))
        ..profiles.add(_server)
        ..subscriptions.add(
          Subscription(
            id: 'a',
            title: 'Source A',
            url: 'https://provider.invalid/feed',
            approvedRouting: _approved,
            sourceApps: apps,
          ),
        )
        ..settings['mode'] = 'tun'
        ..mode = 'tun'
        ..state = 'running';
      addTearDown(client.dispose);
      client.status = {
        'profileSourceSupported': true,
        'connectionPending': false,
        'processRouteGuard': true,
        'activeProfile': _server.fingerprint,
        'activeSource': 'ca978112ca1bbdca',
        'activeRuleDigest': subscriptionRuleDigest(effective, client.geoRevision),
      };
      expect(client.usingSubscriptionRouting, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );
      // The confirmed session replaces the editor. Its visible summary must
      // disclose the local bypass even when the original rules proxy everything.
      expect(
        find.textContaining(RegExp('напрямую|в обход VPN', caseSensitive: false)),
        findsWidgets,
      );
    });
  }
}
