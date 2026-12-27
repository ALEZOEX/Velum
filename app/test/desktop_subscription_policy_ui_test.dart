import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';
import 'package:velum/route_profiles.dart';

const _policy = RouteProfile('Xray', 'rules', [
  {'type': 'domain', 'value': 'example.invalid', 'action': 'direct'},
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
]);
const _source = Subscription(
  id: 'a',
  title: 'Source A',
  url: 'https://provider.invalid/secret',
  suggestedRouting: _policy,
);
const _server = Profile(
  'socks5://example.invalid:443',
  'Server',
  id: '1',
  subscriptionId: 'a',
);

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused')) {
    profiles.add(_server);
    subscriptions.add(_source);
    state = 'disconnected';
  }

  @override
  bool get usingSubscriptionRouting => running && confirmed;
  bool confirmed = false;
  final choices = <(String, bool)>[];

  @override
  Future<void> setSubscriptionRouting(
    Subscription source, {
    required bool enabled,
  }) async {
    choices.add((source.id, enabled));
    subscriptions[subscriptions.indexOf(source)] = source.copyWith(
      replaceApproval: true,
      approvedRouting: enabled ? source.suggestedRouting : null,
    );
    notifyListeners();
  }

  void update() => notifyListeners();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('desktop management keeps the source review available', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final client = _Client();
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('Настройки подписки'));
    await _tap(tester, find.text('Управление подпиской'));
    final tile = find.text('Правила подписки');
    await _tap(tester, tile);
    await _tap(tester, find.text('Закрыть'));
    expect(client.choices, isEmpty);
    await _tap(tester, tile);
    await _tap(tester, find.text('Принять правила'));
    expect(client.choices, [('a', true)]);
    await _tap(tester, tile);
    await _tap(tester, find.text('Вернуть общий профиль'));
    expect(client.choices, [('a', true), ('a', false)]);
    expect(tile, findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
  });

  testWidgets('only confirmed source routes replace the general profile UI', (
    tester,
  ) async {
    final client = _Client()
      ..state = 'running'
      ..status = {'activeProfile': _server.fingerprint};
    addTearDown(client.dispose);
    client.subscriptions[0] = _source.copyWith(
      replaceApproval: true,
      approvedRouting: _policy,
    );
    client.settings['routeProfiles'] = [_policy.toJson()];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    final active = find.text('Действуют правила подписки');
    expect(active, findsNothing);
    expect(find.text(defaultRouteProfile), findsOneWidget);
    client.confirmed = true;
    client.update();
    await tester.pumpAndSettle();
    expect(find.text(defaultRouteProfile), findsNothing);
    expect(find.text('Симуляция'), findsNothing);
    expect(find.text('Активные маршруты'), findsOneWidget);
    await _tap(tester, active);
    expect(find.text('Source A'), findsOneWidget);
    await _tap(tester, find.text('Закрыть'));

    client.profiles.add(
      const Profile(
        'socks5://other.invalid:443',
        'Other',
        id: '2',
        subscriptionId: 'b',
      ),
    );
    client.subscriptions.add(
      const Subscription(
        id: 'b',
        title: 'Source B',
        url: '',
        approvedRouting: _policy,
      ),
    );
    client.selected = 1;
    client.update();
    await tester.pumpAndSettle();
    expect(client.activeProfileMismatch, isTrue);
    expect(active, findsNothing);
    expect(find.text('Подключён другой сервер'), findsOneWidget);
    expect(find.text(defaultRouteProfile), findsNothing);
    client.state = 'disconnected';
    client.update();
    await tester.pumpAndSettle();
    expect(find.text(defaultRouteProfile), findsOneWidget);
  });
}
