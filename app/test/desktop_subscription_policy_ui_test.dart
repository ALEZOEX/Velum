import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/subscription_routing.dart';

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
    status = {
      'profileSourceSupported': true,
      'windowsTunOwnerVersion': 2,
      'linuxTunUdpLeaseVersion': 2,
      'activeRuleDigest': '',
      'connectionPending': false,
    };
  }

  final choices = <(String, bool)>[];
  final removals = <String>[];

  @override
  Future<void> removeSubscription(String id) async {
    removals.add(id);
    subscriptions.removeWhere((value) => value.id == id);
    profiles.removeWhere((value) => value.subscriptionId == id);
    notifyListeners();
  }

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
  testWidgets('Desktop subscription controls have one actionable spoken name', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    for (final title in [
      'Обновить подписку',
      'Проверить пинг (TCP)',
      'Настройки подписки',
    ]) {
      final button = find.bySemanticsLabel(title);
      expect(button, findsOneWidget, reason: title);
      expect(find.byTooltip(title), findsOneWidget);
      final info = tester.getSemantics(button).getSemanticsData();
      expect(info.hasAction(SemanticsAction.tap), isTrue);
      expect(info.tooltip, isEmpty);
    }
    client.updatingSubscriptions.add('a');
    client.update();
    await tester.pump();
    final disabled = tester.getSemantics(
      find.bySemanticsLabel('Обновить подписку'),
    );
    expect(disabled.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
    client.updatingSubscriptions.remove('a');
    client.update();
    await tester.pumpAndSettle();
    await _tap(tester, find.bySemanticsLabel('Настройки подписки'));
    expect(find.text('Правила подписки'), findsOneWidget);
    expect(find.text('Удалить подписку'), findsOneWidget);
  });

  testWidgets('Home opens routing and the app picker for that exact feed', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    client.settings['mode'] = 'tun';
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('Настройки подписки'));
    expect(find.text('Приложения для этой подписки'), findsNothing);
    await _tap(tester, find.text('Правила подписки'));
    expect(client.choices, isEmpty);
    await _tap(tester, find.text('Принять правила'));
    expect(client.choices, [('a', true)]);
    await _tap(tester, find.byTooltip('Настройки подписки'));
    await _tap(tester, find.text('Приложения для этой подписки'));
    expect(find.text('Приложения подписки · TUN'), findsOneWidget);
    await _tap(tester, find.text('Напрямую'));
    expect(find.text('Выбрать файл'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Сохранить'))
          .onPressed,
      isNull,
    );
    await _tap(tester, find.text('Отмена'));
    expect(client.choices, [('a', true)]);
    expect(client.removals, isEmpty);
  });

  testWidgets('Home delete confirms the whole feed and refuses stale consent', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    client.profiles.add(
      const Profile(
        'socks5://example.invalid:444',
        'Other',
        id: '2',
        subscriptionId: 'a',
      ),
    );
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    Future<void> open() async {
      await _tap(tester, find.byTooltip('Настройки подписки'));
      await _tap(tester, find.text('Удалить подписку'));
      expect(find.textContaining('Серверов к удалению · 2'), findsOneWidget);
      expect(find.textContaining('secret'), findsNothing);
    }

    await open();
    await _tap(tester, find.text('Отмена'));
    expect(client.removals, isEmpty);
    await open();
    client.subscriptions[0] = _source.copyWith(title: 'New source');
    client.update();
    await _tap(tester, find.text('Продолжить'));
    expect(client.removals, isEmpty);
    expect(client.profiles, hasLength(2));
    await open();
    await _tap(tester, find.text('Продолжить'));
    expect(client.removals, ['a']);
    expect(client.profiles, isEmpty);
  });

  testWidgets('Home protects the active subscription and a pending retry', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('Настройки подписки'));
    final remove = find.widgetWithText(ListTile, 'Удалить подписку');
    expect(tester.widget<ListTile>(remove).enabled, isTrue);
    // Another client can connect while the sheet is already open.
    client
      ..state = 'running'
      ..update();
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(remove).enabled, isFalse);
    client
      ..state = 'disconnected'
      ..status['connectionPending'] = true
      ..update();
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(remove).enabled, isFalse);
    client.status['connectionPending'] = false;
    client.update();
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(remove).enabled, isTrue);
    expect(client.removals, isEmpty);
  });

  testWidgets('a retry or legacy service cannot accept proposed rules', (
    tester,
  ) async {
    final client = _Client()..status['connectionPending'] = true;
    addTearDown(client.dispose);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('Настройки подписки'));
    await _tap(tester, find.text('Управление подпиской'));
    await _tap(tester, find.text('Правила подписки'));
    final button = find.widgetWithText(FilledButton, 'Принять правила');
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    client.status = {};
    client.update();
    await tester.pumpAndSettle();
    expect(
      find.textContaining('нужна обновлённая служба Velum'),
      findsOneWidget,
    );
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    expect(client.choices, isEmpty);
  });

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
    client.subscriptions[0] = _source.copyWith(
      replaceApproval: true,
      approvedRouting: _policy,
    );
    client.update();
    await tester.pumpAndSettle();
    expect(find.text('Служба не подтвердила правила подписки'), findsOneWidget);
    expect(active, findsNothing);
    expect(find.text(defaultRouteProfile), findsNothing);
    client.status = {
      'activeProfile': _server.fingerprint,
      'connectionPending': false,
      'profileSourceSupported': true,
      'windowsTunOwnerVersion': 2,
      'activeSource': 'ca978112ca1bbdca',
      'activeRuleDigest': subscriptionRuleDigest(_policy, client.geoRevision),
    };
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
