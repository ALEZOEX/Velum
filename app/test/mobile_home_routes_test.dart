import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_source_apps.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_app_scope.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_profiles.dart';

void main() {
  for (final approved in [false, true]) {
    testWidgets('pinned Android routes with 193 servers, approved: $approved', (
      t,
    ) async {
      t.view.physicalSize = approved
          ? const Size(320, 568)
          : const Size(390, 844);
      t.view.devicePixelRatio = 1;
      if (approved) t.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      const apps = MethodChannel('app.velum/apps');
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(apps, (call) async {
        expect(call.method, 'list');
        return {'apps': [], 'mode': 'all', 'selected': []};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apps, null));
      var catalogReads = 0;
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          if (method != 'geodata' || body != null) fail(method);
          catalogReads++;
          return {'entries': []};
        },
      )..state = 'disconnected';
      addTearDown(client.dispose);
      const rules = RouteProfile('Xray', 'rules', [
        {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
        {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
      ]);
      for (final id in ['other', 'games']) {
        client.subscriptions.add(
          Subscription(
            id: id,
            title: id,
            url: 'https://$id.invalid',
            suggestedRouting: rules,
            approvedRouting: approved ? rules : null,
            androidApps: approved && id == 'games'
                ? AndroidSourceApps('except', {
                    'org.example.game': '10123:${'A' * 43}=',
                  })
                : const AndroidSourceApps.inherit(),
          ),
        );
      }
      for (var i = 0; i < 193; i++) {
        client.profiles.add(
          parseProfile(
            'socks5://node$i.invalid:1080#Node$i',
            subscriptionId: i == 192 ? 'other' : 'games',
          ).copyWith(favorite: approved && i == 1),
        );
      }
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      Future<void> tap(Finder target) async {
        if (target.hitTestable().evaluate().isEmpty) {
          await Scrollable.ensureVisible(t.element(target), alignment: .5);
          await t.pumpAndSettle();
        }
        expect(target.hitTestable(), findsOneWidget);
        await t.tap(target);
        await t.pumpAndSettle();
      }

      final routes = approved
          ? find.byTooltip('Маршруты')
          : find.text('Маршруты');
      final button = find
          .ancestor(of: routes, matching: find.bySubtype<ButtonStyleButton>())
          .first;
      expect(t.getSize(button).shortestSide, greaterThanOrEqualTo(48));
      await t.drag(
        find.byKey(const ValueKey('home-feed')),
        const Offset(0, -900),
      );
      await t.pumpAndSettle();
      expect(routes.hitTestable(), findsOneWidget);
      if (approved) {
        final search = find.byTooltip('Все серверы · 193');
        expect(t.getSize(search).shortestSide, greaterThanOrEqualTo(48));
        await tap(search);
        final navigation = find.byType(NavigationBar);
        expect(t.widget<NavigationBar>(navigation).selectedIndex, 1);
        await t.tap(find.byType(NavigationDestination).first);
        await t.pumpAndSettle();
        await tap(find.text('Избранное'));
        expect(find.byKey(const ValueKey('favorite-servers')), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
      }
      await t.tap(routes);
      await t.pumpAndSettle();
      expect(catalogReads, 0);
      await tap(find.widgetWithText(ListTile, 'Геобазы'));
      expect(find.byType(RouteCatalogPage), findsOneWidget);
      expect(catalogReads, 1);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(client.selected, 0);
      expect(
        client.subscriptions.last.approvedRouting,
        approved ? rules : null,
      );
      final global = find.widgetWithText(ListTile, 'Приложения VPN');
      expect(
        find.textContaining('Общий выбор не действует для этой подписки'),
        approved ? findsOneWidget : findsNothing,
      );
      for (final state in ['running', 'disconnected']) {
        client.state = state;
        client.busy = state == 'disconnected';
        client.notifyListeners();
        await t.pump();
        expect(t.widget<ListTile>(global).enabled, isFalse);
      }
      client.busy = false;
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(t.widget<ListTile>(global).enabled, isTrue);
      if (!approved) {
        await tap(global);
        expect(find.byType(MobileAppScope), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
      }
      await tap(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.text('Правила подписки'),
        ),
      );
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('games'),
        ),
        findsOneWidget,
      );
      final local = find.widgetWithText(
        ListTile,
        'Приложения для этой подписки',
      );
      if (approved) {
        await tap(find.text('Приложения для этой подписки'));
        expect(find.text('Приложения подписки'), findsOneWidget);
      } else {
        expect(local, findsNothing);
        expect(find.text('Принять правила'), findsOneWidget);
      }
    });
  }
}
