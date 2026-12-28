import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_subscription_routing.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

const _proposal = RouteProfile('Xray', 'rules', [
  {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Review must stay local'),
      ) {
    state = 'disconnected';
  }

  @override
  final RouteCatalog routeCatalog = {};

  void finishDownload() {
    routeCatalog['geoip'] = {'ru'};
    notifyListeners();
  }
}

Future<_Client> _show(WidgetTester tester, Subscription source) async {
  final client = _Client();
  addTearDown(client.dispose);
  client.subscriptions.add(source);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ListView(
          children: [
            SubscriptionRoutingTile(
              client: client,
              source: source,
              showNextStep: true,
            ),
          ],
        ),
      ),
    ),
  );
  return client;
}

void main() {
  testWidgets('Geo readiness leads to review without accepting direct', (
    tester,
  ) async {
    final source = Subscription(
      id: 'one',
      title: 'token=secret',
      url: 'https://example.invalid/secret',
      suggestedRouting: _proposal,
    );
    final client = await _show(tester, source);
    expect(find.textContaining('загрузку недостающих геобаз'), findsOneWidget);
    expect(find.textContaining('в обход VPN'), findsOneWidget);
    client.finishDownload();
    await tester.pump();
    expect(find.textContaining('загрузку недостающих геобаз'), findsNothing);
    expect(
      find.textContaining('Если согласны, нажмите «Принять правила»'),
      findsOneWidget,
    );
    await tester.tap(find.text('Правила подписки'));
    await tester.pumpAndSettle();
    expect(find.text('Принять правила'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    expect(source.approvedRouting, isNull);
  });

  testWidgets('saved choice refers to next connection without asking again', (
    tester,
  ) async {
    final client = await _show(
      tester,
      Subscription(
        id: 'one',
        title: 'Example',
        url: 'https://example.invalid',
        suggestedRouting: _proposal,
        approvedRouting: _proposal,
      ),
    );
    expect(find.textContaining('проверьте загрузку геобаз'), findsOneWidget);
    client.finishDownload();
    await tester.pump();
    expect(find.textContaining('для следующего подключения'), findsOneWidget);
    expect(find.textContaining('Принять правила'), findsNothing);
  });
}
