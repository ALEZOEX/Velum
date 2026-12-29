import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/route_profiles.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      );

  final refreshes = <String>[];
  final reply = Completer<void>();

  @override
  Future<void> updateSubscription(String id) async {
    refreshes.add(id);
    updatingSubscriptions.add(id);
    notifyListeners();
    try {
      await reply.future;
      final i = subscriptions.indexWhere((s) => s.id == id);
      subscriptions[i] = subscriptions[i].copyWith(
        lastUpdated: DateTime.utc(2026, 12, 1),
      );
    } finally {
      updatingSubscriptions.remove(id);
      notifyListeners();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await (FontLoader('ArenaSans')
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Bold.ttf')))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });
  for (final (width, height, scale, multiple) in [
    (360, 640, 1.0, false),
    (320, 568, 1.3, false),
    (360, 640, 1.0, true),
  ]) {
    testWidgets(
      'Refresh expanded provider without scrolling ${width}x$height ($scale, multi=$multiple)',
      (t) async {
        final view = t.view;
        view.devicePixelRatio = 2;
        view.physicalSize = Size(2.0 * width, 2.0 * height);
        view.padding = const FakeViewPadding(top: 48, bottom: 48);
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(view.reset);
        final client = _Client()
          ..state = 'disconnected'
          ..selected = 189;
        addTearDown(client.dispose);
        client.subscriptions.addAll([
          const Subscription(
            id: 'lab',
            title: 'VelumLab',
            url: 'https://provider.invalid/feed',
            fullXray: true,
            suggestedRouting: RouteProfile('Xray', 'rules', [
              {'type': 'geosite', 'value': 'ru', 'action': 'direct'},
              {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
              {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
            ]),
          ),
          if (multiple)
            const Subscription(
              id: 'second',
              title: 'Other',
              url: 'https://other.invalid/feed',
            ),
        ]);
        for (var n = 0; n < 193; n++) {
          client.profiles.add(
            Profile(
              'socks5://127.0.0.1:${41001 + n}',
              'Partner $n',
              id: 'fixture-$n',
              subscriptionId: 'lab',
            ),
          );
        }
        await t.pumpWidget(MobileApp(client: client));
        await t.pumpAndSettle();
        // Compact navigation displays icons only. Tap the actual destination.
        await t.tap(
          find.byWidgetPredicate(
            (w) => w is NavigationDestination && w.label == 'Подписки',
          ),
        );
        await t.pumpAndSettle();
        expect(find.text('Серверы · 193').hitTestable(), findsOneWidget);
        final refresh = find.widgetWithText(FilledButton, 'Обновить').first;
        final box = t.getRect(refresh);
        final bar = t.getRect(find.byType(NavigationBar));
        expect(
          box.bottom,
          lessThanOrEqualTo(bar.top),
          reason: 'Button $box, tabs $bar',
        );
        expect(box.height, greaterThanOrEqualTo(48));
        expect(
          refresh.hitTestable(),
          findsOneWidget,
          reason: 'Refresh at $box',
        );
        await t.tap(refresh);
        await t.pump();
        expect(client.refreshes, ['lab']);
        expect(find.text('Обновление…').hitTestable(), findsOneWidget);
        client.reply.complete();
        await t.pumpAndSettle();
        expect(client.selected, 189);
        expect(client.profiles, hasLength(193));
        expect(
          client.subscriptions.first.lastUpdated,
          DateTime.utc(2026, 12, 1),
        );
        expect(t.takeException(), isNull);
      },
    );
  }
}
