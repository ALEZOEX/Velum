import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_quick_actions.dart';
import 'package:velum/xray_subscription.dart' show subscriptionTransportDigest;

class _Feed extends VelumClient {
  _Feed()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      ) {
    state = 'disconnected';

    for (var i = 0; i < 193; i++) {
      profiles.add(
        parseProfile(
          'socks5://node$i.invalid:1080#Node$i',
          subscriptionId: 'a',
        ),
      );
    }
    subscriptions.add(
      Subscription(
        id: 'a',
        title: 'Пробная подписка',
        url: 'https://feed.invalid',
        autoTransports: {
          for (final p in profiles.skip(191))
            subscriptionTransportDigest(p.providerUri),
        },
      ),
    );
  }
}

void main() {
  late _Feed client;

  Future<void> mount(WidgetTester t, Widget home) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(client.dispose);
    await t.pumpWidget(home);
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets(
    'compact home opens Auto and navigates to subscriptions and servers',
    (t) async {
      client = _Feed();
      await mount(t, MobileApp(client: client));
      for (final updating in [true, false]) {
        client.busy = !updating;
        if (updating) client.updatingSubscriptions.add('a');
        client.notifyListeners();
        await t.pump();
        final refresh = find.byKey(const ValueKey('home-refresh-a'));
        expect(t.widget<IconButton>(refresh).onPressed, isNull);
        for (final label in ['Автоподбор', 'Пинг']) {
          final button = find.widgetWithText(TextButton, label);
          expect(t.widget<TextButton>(button).onPressed, isNull);
        }
        client.updatingSubscriptions.clear();
      }
      client.busy = false;
      client.notifyListeners();
      await t.pumpAndSettle();
      final refresh = find.byKey(const ValueKey('home-refresh-a'));
      await t.ensureVisible(refresh);
      await t.pumpAndSettle();
      expect(refresh.hitTestable(), findsOneWidget);
      expect(t.widget<IconButton>(refresh).onPressed, isNotNull);
      expect(client.selected, 0);
      await tap(t, find.text('Автоподбор'));
      await tap(t, find.text('Отмена'));
      await tap(t, find.byType(NavigationDestination).at(2));
      expect(
        t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        2,
      );
      await tap(t, find.byType(NavigationDestination).first);
      await tap(t, find.text('Все серверы · 193'));
      expect(
        t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        1,
      );
      expect(client.selected, 0);
    },
  );

  testWidgets(
    'named provider Auto precedes server rows and survives a running tunnel',
    (t) async {
      client = _Feed();
      client.subscriptions[0] = client.subscriptions.first.copyWith(
        autoTitle: 'Quantum | Авто',
      );
      await mount(t, MobileApp(client: client));
      final row = find.byKey(const ValueKey('home-auto-a'));
      expect(find.text('Quantum | Авто'), findsOneWidget);
      expect(t.getSize(row).height, greaterThanOrEqualTo(48));
      // The selected connection moves above the feed on narrow screens.
      // Compare with the first independent server inside the expanded group.
      await t.ensureVisible(row);
      await t.pumpAndSettle();
      final scroll = Scrollable.of(t.element(row)).position;
      final rowY = t.getTopLeft(row).dy + scroll.pixels;
      final rowScroll = scroll.pixels;
      final first = find.byKey(ObjectKey(client.profiles[1]));
      await t.dragUntilVisible(
        first,
        find.byKey(const ValueKey('home-feed')),
        const Offset(0, -180),
      );
      await t.pumpAndSettle();
      expect(rowY, lessThan(t.getTopLeft(first).dy + scroll.pixels));
      scroll.jumpTo(rowScroll);
      await t.pumpAndSettle();
      await tap(t, row);
      expect(
        find.text('Серверов в группе Auto провайдера · 2'),
        findsOneWidget,
      );
      expect(find.textContaining('Выбор один раз'), findsOneWidget);
      await tap(t, find.text('Отмена'));
      client.state = 'running';
      client.notifyListeners();
      await t.pump();
      expect(t.widget<ListTile>(row).onTap, isNull);
      expect(find.text('Quantum | Авто'), findsOneWidget);
      expect(client.profiles, hasLength(193));
      expect(client.selected, 0);
    },
  );

  testWidgets(
    'compact Auto probes provider members only and allows cancellation',
    (t) async {
      client = _Feed();
      final hosts = <String>[];
      final cancelled = <String>[];
      await mount(
        t,
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MobileQuickActions(
                client: client,
                connect: (host, port) async {
                  hosts.add(host);
                  final task = Completer<Socket>();
                  return ConnectionTask.fromSocket(task.future, () {
                    cancelled.add(host);
                    task.completeError(const SocketException('cancelled'));
                  });
                },
              ),
            ),
          ),
        ),
      );
      await tap(t, find.text('Автоподбор'));
      expect(
        find.text('Серверов в группе Auto провайдера · 2'),
        findsOneWidget,
      );
      expect(hosts, isEmpty);
      await tap(t, find.text('Только TCP'));
      expect(hosts, unorderedEquals(['node191.invalid', 'node192.invalid']));
      await tap(t, find.textContaining('Отмена · TCP'));
      expect(cancelled, unorderedEquals(hosts));
      expect(client.selected, 0);
    },
  );
}
