import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/desktop_source_apps.dart';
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
  test(
    'provider disclosure follows approved rules, ignoring new proposals',
    () {
      final direct = _approved.copyWith(
        rules: [
          {'type': 'domain', 'value': 'example.invalid', 'action': 'direct'},
          ..._approved.rules,
        ],
      );
      final source = Subscription(
        id: 'a',
        title: 'Source A',
        url: 'https://provider.invalid/feed',
        approvedRouting: _approved,
        suggestedRouting: direct,
      );
      expect(sourceTrafficNotice(source), contains('нет прямого выхода'));
      final updated = source.copyWith(
        replaceApproval: true,
        approvedRouting: direct,
      );
      expect(sourceTrafficNotice(updated), contains('раскрыть ваш IP'));
    },
  );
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
        'windowsTunOwnerVersion': 2,
        'connectionPending': false,
        'processRouteGuard': true,
        'linuxTunUdpLeaseVersion': 2,
        'activeProfile': _server.fingerprint,
        'activeSource': 'ca978112ca1bbdca',
        'activeRuleDigest': subscriptionRuleDigest(
          effective,
          client.geoRevision,
        ),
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
        find.textContaining(
          RegExp('напрямую|в обход VPN', caseSensitive: false),
        ),
        findsWidgets,
      );
      expect(find.textContaining('раскрыть ваш IP'), findsOneWidget);
      expect(
        find.textContaining(RegExp('локальный прокси', caseSensitive: false)),
        findsOneWidget,
      );
      final process = apps.processes.single;
      expect(find.textContaining(process), findsNothing);
      expect(find.bySemanticsLabel(RegExp(RegExp.escape(process))), findsNothing);
      expect(find.bySemanticsLabel(RegExp('раскрыть ваш IP')), findsOneWidget);
      final active = find.text('Действуют правила подписки');
      await tester.tap(active);
      await tester.pumpAndSettle();
      final preview = find.text('Итоговые правила · 3');
      expect(find.text('Все правила · 2'), findsOneWidget);
      await tester.ensureVisible(preview);
      await tester.pumpAndSettle();
      await tester.tap(preview);
      await tester.pumpAndSettle();
      expect(find.text(apps.processes.single), findsOneWidget);
      final only = mode == SourceAppMode.only;
      expect(
        find.text(only ? '1. Процесс · Через прокси' : '1. Процесс · Напрямую'),
        findsOneWidget,
      );
      expect(
        find.text(
          only ? '2. Протокол · Напрямую' : '2. Протокол · Через прокси',
        ),
        findsOneWidget,
      );
    });
  }
}
