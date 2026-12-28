import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super.android(directory: Directory('unused'), request: request) {
    state = 'running';
    subscriptions.add(
      const Subscription(
        id: 'a',
        title: 'Европа',
        url: 'https://feed.invalid',
        importFormat: SubscriptionFormat.links,
      ),
    );
    for (final (i, name) in [
      'Хельсинки',
      'Вена',
      'Лондон',
      'Рига',
      'Берлин',
      'Осло',
      'Прага',
    ].indexed) {
      profiles.add(
        parseProfile(
          'vless://synthetic@node$i.invalid:443?security=tls&type=xhttp&sni=front.invalid#$name',
          subscriptionId: i == 1 ? null : 'a',
        ).copyWith(favorite: i == 6),
      );
    }
    status = {
      'activeProfile': profiles.first.fingerprint,
      'uptimeSeconds': 3182,
    };
  }

  @override
  Future<void> select(int index) async {
    selected = index;
    notifyListeners();
  }
}

void main() {
  setUpAll(() async {
    await (FontLoader('ArenaSans')
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Bold.ttf')))
        .load();
    await (FontLoader('ArenaMono')
          ..addFont(rootBundle.load('assets/fonts/NotoSansMono-Regular.ttf')))
        .load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });

  for (final size in [
    const Size(390, 844),
    const Size(360, 740),
    const Size(320, 568),
  ]) {
    testWidgets('quick switch on $size', (t) async {
      final calls = <String>[];
      final response = Completer<Map<String, dynamic>>();
      final client = _Client((method, body) async {
        calls.add(method);
        return response.future;
      });
      addTearDown(client.dispose);
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      t.view.padding = const FakeViewPadding(top: 24, bottom: 24);
      addTearDown(t.view.reset);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      final favorite = find.byKey(ObjectKey(client.profiles.last));
      final second = find.byKey(ObjectKey(client.profiles[2]));
      expect(find.byKey(const ValueKey('home-feed')), findsOneWidget);
      final refresh = find.byKey(const ValueKey('home-refresh-a'));
      expect(refresh.hitTestable(), findsOneWidget);
      expect(t.getSize(refresh).shortestSide, greaterThanOrEqualTo(48));
      expect(t.widget<IconButton>(refresh).onPressed, isNotNull);
      for (final name in ['Пинг', 'Проверить HTTPS']) {
        final button = find.widgetWithText(TextButton, name);
        expect(button.hitTestable(), findsOneWidget);
        expect(t.getSize(button).shortestSide, greaterThanOrEqualTo(48));
      }
      final power = find.byKey(const ValueKey('arena-power'));
      expect(power.hitTestable(), findsOneWidget);
      expect(find.text('Туннель запущен').hitTestable(), findsOneWidget);
      if (size.width == 320) {
        final feed = find.byKey(const ValueKey('home-feed'));
        final button = find.byKey(const ValueKey('home-toggle-all'));
        expect(
          t.getRect(refresh).bottom,
          lessThanOrEqualTo(t.getRect(feed).bottom),
        );
        expect(t.getSize(button).shortestSide, greaterThanOrEqualTo(48));
        for (final name in ['Свернуть все', 'Развернуть все']) {
          expect(find.byTooltip(name).hitTestable(), findsOneWidget);
          await t.tap(button);
          await t.pumpAndSettle();
          expect(refresh.hitTestable(), findsOneWidget);
          expect(client.selected, 0);
          expect(calls, isEmpty);
        }
        await t.dragUntilVisible(
          favorite,
          find.byKey(const ValueKey('home-feed')),
          const Offset(0, -140),
        );
        await t.pumpAndSettle();
      } else {
        expect(second.hitTestable(), findsOneWidget);
      }
      expect(favorite.hitTestable(), findsOneWidget);
      expect(t.getSize(favorite).height, greaterThanOrEqualTo(48));
      expect(t.getTopLeft(favorite).dy, lessThan(t.getTopLeft(second).dy));
      // A manual profile belongs to its own section after this provider.
      expect(
        find.byKey(ObjectKey(client.profiles[1])).hitTestable(),
        findsNothing,
      );
      expect(find.bySemanticsLabel('Прага'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('№7 · Прага')), findsOneWidget);
      final point = t.getCenter(favorite);
      await t.tapAt(point);
      await t.tapAt(point);
      await t.pump();
      expect(calls, ['connect']);
      expect(client.selected, 0);
      expect(t.widget<ListTile>(second).enabled, isFalse);
      response.complete({
        'state': 'running',
        'activeProfile': client.profiles.last.fingerprint,
      });
      await t.pumpAndSettle();
      expect(calls, ['connect']);
      expect(client.selected, 6);
      expect(client.running, isTrue);
      expect(find.text('Прага'), findsOneWidget);
      expect(favorite, findsNothing);
      expect(t.takeException(), isNull);
    });
  }
}
