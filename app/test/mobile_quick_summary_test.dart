import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/xray_subscription.dart' show subscriptionTransportDigest;

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      ) {
    state = 'disconnected';
    for (var i = 0; i < 4; i++) {
      profiles.add(
        parseProfile(
          'vless://11111111-1111-4111-8111-111111111111@node$i.invalid:443?security=tls#Node$i',
          subscriptionId: 'feed',
        ),
      );
    }
    subscriptions.add(
      const Subscription(
        id: 'feed',
        title: 'Пробная подписка',
        url: 'https://feed.invalid/list?signature=private-token',
        importFormat: SubscriptionFormat.encodedLinks,
      ),
    );
  }

  int candidateLookups = 0;

  @override
  List<Profile> providerAutoCandidates(Subscription source) {
    candidateLookups++;
    return super.providerAutoCandidates(source);
  }
}

void main() {
  testWidgets(
    'legacy mixed feed still offers review when a non-VLESS row is selected',
    (t) async {
      final client = _Client();
      addTearDown(client.dispose);
      client.subscriptions[0] = const Subscription(
        id: 'feed',
        title: 'Старая подписка',
        url: 'https://feed.invalid/private-token',
      );
      client.profiles[0] = parseProfile(
        'socks5://node.invalid:1080#Other',
        subscriptionId: 'feed',
      );
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      final check = find.text('Видны не все серверы?');
      await t.ensureVisible(check);
      await t.pumpAndSettle();
      await t.tap(check);
      await t.pumpAndSettle();
      expect(
        t
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isTrue,
      );
      expect(find.textContaining('private-token'), findsNothing);
      expect(client.subscriptions.single.fullXray, isFalse);
      expect(client.selected, 0);
    },
  );

  testWidgets('short import offers Xray review before the first refresh', (
    t,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    final feed = find.byKey(const ValueKey('home-feed'));
    final source = find.text('Серверов в подписке · 4');
    await t.dragUntilVisible(source, feed, const Offset(0, -160));
    await t.pumpAndSettle();
    expect(source.hitTestable(), findsOneWidget);
    expect(find.text('Все серверы · 4').hitTestable(), findsOneWidget);
    expect(find.text('Ниже только часть списка'), findsNothing);
    final check = find.text('Видны не все серверы?');
    await t.dragUntilVisible(check, feed, const Offset(0, 160));
    await t.pumpAndSettle();
    expect(check.hitTestable(), findsOneWidget);
    await t.tap(check);
    await t.pumpAndSettle();
    expect(find.text('Полный список Xray'), findsOneWidget);
    expect(
      t
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, 'Полный список Xray'),
          )
          .selected,
      isTrue,
    );
    expect(client.subscriptions.single.fullXray, isFalse);
    expect(find.textContaining('private-token'), findsNothing);
    await t.ensureVisible(find.text('Отмена'));
    await t.pumpAndSettle();
    await t.tap(find.text('Отмена'));
    await t.pumpAndSettle();
    expect(client.subscriptions.single.fullXray, isFalse);
    expect(
      client.subscriptions.single.url,
      'https://feed.invalid/list?signature=private-token',
    );
    expect(client.candidateLookups, 0);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'provider Auto is visible before a tap without enumerating targets',
    (t) async {
      final client = _Client();
      addTearDown(client.dispose);
      client.profiles.addAll([
        for (var i = 4; i < 193; i++)
          parseProfile(
            'socks5://node$i.invalid:1080#Node$i',
            subscriptionId: 'feed',
          ),
        parseProfile('socks5://other.invalid:1080#Other'),
      ]);
      client.subscriptions[0] = client.subscriptions.single.copyWith(
        fullXray: true,
        importFormat: SubscriptionFormat.xray,
        autoTransports: {
          subscriptionTransportDigest(client.profiles.first.providerUri),
        },
      );
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      for (var i = 0; i < 3; i++) {
        client.notifyListeners();
        await t.pump();
      }
      expect(find.textContaining('в группе Auto провайдера'), findsOneWidget);
      expect(find.text('Серверов в подписке · 193'), findsOneWidget);
      expect(find.text('Все серверы · 194'), findsOneWidget);
      expect(find.text('Ниже только часть списка'), findsNothing);
      expect(find.byKey(const ValueKey('home-feed')), findsOneWidget);
      expect(find.text('Видны не все серверы?'), findsNothing);
      expect(client.candidateLookups, 0);
      client.profiles.removeAt(1);
      client.subscriptions[0] = client.subscriptions.single.copyWith(
        autoTransports: {},
      );
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.textContaining('в группе Auto провайдера'), findsNothing);
      expect(find.text('Серверов в подписке · 192'), findsOneWidget);
      client.selected = client.profiles.length - 1;
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.textContaining('Серверов в подписке'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );
}
