import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_subscription_routing.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

void main() {
  for (final block in [false, true]) {
    testWidgets(
      'selected apps count only effective Geo dependencies (block=$block)',
      (tester) async {
        final policy = RouteProfile('Xray', 'rules', [
          {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
          if (block) {'type': 'geosite', 'value': 'steam', 'action': 'block'},
          {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
          {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
        ]);
        final source = Subscription(
          id: 'one',
          title: 'Source',
          url: 'https://feed.invalid',
          approvedRouting: policy,
          suggestedRouting: policy,
          sourceApps: SourceAppPolicy(SourceAppMode.only, [
            Platform.isWindows ? 'browser.exe' : '/usr/bin/browser',
          ]),
        );
        final client = VelumClient(directory: Directory('unused'))
          ..subscriptions.add(source)
          ..state = 'disconnected'
          ..settings['mode'] = 'tun'
          ..status = {
            'profileSourceSupported': true,
            'windowsTunOwnerVersion': 2,
            'activeRuleDigest': '',
            'connectionPending': false,
            'processRouteGuard': true,
            'linuxTunUdpLeaseVersion': 2,
          };
        addTearDown(client.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SubscriptionRoutingTile(client: client, source: source),
            ),
          ),
        );
        final label = block ? 'Геобаз готово · 0 из 1' : 'Геобазы не нужны';
        expect(find.textContaining(label), findsOneWidget);
        await tester.tap(find.text('Правила подписки'));
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        expect(
          find.textContaining('нет GeoIP и GeoSite'),
          block ? findsNothing : findsOneWidget,
        );
        expect(
          find.textContaining('Не хватает геобаз'),
          block ? findsOneWidget : findsNothing,
        );
        expect(
          find.text('Повторить загрузку'),
          block ? findsOneWidget : findsNothing,
        );
      },
    );
  }
}
