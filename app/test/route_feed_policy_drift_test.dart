import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/route_exchange.dart';
import 'package:velum/route_feeds.dart';
import 'package:velum/route_profiles.dart';

const _proxy = {
  'type': 'domain',
  'value': 'vpn.example.org',
  'action': 'proxy',
};
const _block = {
  'type': 'domain',
  'value': 'ads.example.org',
  'action': 'block',
};
const _direct = {'type': 'domain', 'value': 'example.org', 'action': 'direct'};
const _original = RouteProfile('Feed', 'rules', [_proxy, _block, _direct]);
const _active = RouteProfile('Local', 'rules', [_block]);

class _Client extends VelumClient {
  _Client(this.update) : super(directory: Directory('unused')) {
    state = 'disconnected';
    settings = {
      ...settings,
      ...const RoutingProfiles(_active, [_original]).patch(),
      'routeFeeds': {'Feed': 'https://feed.invalid/rules'},
    };
  }

  final RouteProfile update;

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<RouteProfile> downloadRouting(Uri url) async =>
      importRouting(update.export(), android: false);

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    if (value.containsKey('routeFeeds')) {
      value = prepareRouteFeedPatch(settings, value, android: false).patch;
    }
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  for (final (change, rules) in const [
    ('drops proxy and block', [_direct]),
    ('moves direct ahead of proxy and block', [_direct, _proxy, _block]),
  ]) {
    testWidgets('feed that $change needs separate activation', (tester) async {
      final update = _original.copyWith(rules: rules);
      final client = _Client(update);
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );
      Future<void> tap(Finder target) async {
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      RoutingProfiles profiles() =>
          RoutingProfiles.read(client.settings, android: false);

      await tap(find.text('Local'));
      await tap(find.byTooltip('Обновить подписку Feed'));
      expect(profiles().others.single.toJson(), _original.toJson());
      final preview = tester.widgetList<Text>(
        find.textContaining(' · Домен и поддомены · '),
      );
      expect(preview.map((text) => text.data), [
        'Напрямую · Домен и поддомены · example.org',
        if (rules.contains(_proxy))
          'Через прокси · Домен и поддомены · vpn.example.org',
        if (rules.contains(_block))
          'Блокировать · Домен и поддомены · ads.example.org',
      ]);
      await tap(find.text('Обновить'));
      expect(profiles().active.toJson(), _active.toJson());
      expect(profiles().others.single.toJson(), update.toJson());

      for (final choice in ['Отмена', 'Выбрать профиль']) {
        await tap(find.text('Local'));
        await tap(find.text('Feed'));
        expect(find.text('Разрешить прямой выход?'), findsOneWidget);
        expect(profiles().active.toJson(), _active.toJson());
        await tap(find.text(choice));
        expect(
          profiles().active.toJson(),
          choice == 'Отмена' ? _active.toJson() : update.toJson(),
        );
      }
    });
  }
}
