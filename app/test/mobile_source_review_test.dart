import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';
import 'package:velum/subscription_review.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );

  final requests = <(Subscription, String?)>[];
  int saves = 0;
  final formats = <bool?>[];

  @override
  Future<void> updateSubscription(String id) async => fail('Unexpected update');

  @override
  Future<SubscriptionReview> previewSubscription(
    Subscription source, {
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    requests.add((source, userAgent));
    formats.add(fullXray);
    return SubscriptionReview(
      current: profiles.length,
      received: 188,
      imported: 188,
      withSni: 188,
      tcp: 188,
      xhttp: 0,
      format: SubscriptionFormat.xray,
      userAgentChanged: userAgent != source.userAgent,
      onApply: () async {
        if (!subscriptions.any((s) => identical(s, source))) {
          throw const FormatException('Подписка изменилась.');
        }
        saves++;
        subscriptions[0] = source.copyWith(
          userAgent: userAgent,
          fullXray: fullXray,
        );
        notifyListeners();
      },
    );
  }
}

void main() {
  const sub = Subscription(
    id: 'a',
    title: 'Север',
    url: 'https://provider.invalid/private-token',
    userAgent: 'Private/1',
    importFormat: SubscriptionFormat.links,
    importSummary: 'Импортировано 2 из 2. Пропущено дублей 0.',
  );
  final review = find.text('Проверить ответ подписки');
  late _Client client;
  setUp(() => client = _Client());
  tearDown(() => client.dispose());

  Future<void> mount(WidgetTester tester, Subscription source) async {
    client.subscriptions.add(source);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileSubscriptions(
              client: client,
              onImport: () => fail('Unexpected import'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  for (final format in [
    null,
    SubscriptionFormat.links,
    SubscriptionFormat.encodedLinks,
  ]) {
    testWidgets('saved VLESS list offers an explicit full check ($format)', (
      t,
    ) async {
      final saved = Subscription(
        id: 'legacy',
        title: 'Сохранённая подписка',
        url: 'https://provider.invalid/private-token',
        importFormat: format,
      );
      client.profiles.addAll([
        for (var i = 0; i < 4; i++)
          Profile(
            'vless://test@node$i.invalid:443',
            'Node$i',
            subscriptionId: saved.id,
          ),
      ]);
      expect(client.discoveryMessage(saved), isNull);
      await mount(t, saved);
      await tap(t, find.text('Сравнить с полным списком Xray'));
      expect(
        t
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isTrue,
      );
      expect(client.requests, isEmpty);
      expect(find.textContaining('private-token'), findsNothing);
      await tap(t, find.text('Проверить'));
      expect(client.formats, [true]);
      await tap(t, find.text('Отмена'));
      expect(client.saves, 0);
      expect(client.profiles, hasLength(4));
      expect(client.subscriptions.single, same(saved));
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('opted-out VLESS feed explains how to resume discovery', (
    t,
  ) async {
    final saved = sub.copyWith(originalOnly: true);
    client.profiles.add(
      const Profile(
        'vless://test@here.invalid:443',
        'Here',
        subscriptionId: 'a',
      ),
    );
    await mount(t, saved);
    final hint = find.textContaining('Автопоиск полного списка Xray выключен');
    expect(hint, findsOneWidget);
    expect(find.textContaining('«Автоматически»'), findsOneWidget);
    expect(find.textContaining('Velum/0.2'), findsOneWidget);
    expect(find.textContaining('Private/1'), findsNothing);
    expect(find.textContaining('private-token'), findsNothing);
    expect(t.renderObject<RenderParagraph>(hint).didExceedMaxLines, isFalse);
    await tap(t, review);
    expect(
      t
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, 'Только исходная ссылка'),
          )
          .selected,
      isTrue,
    );
    await tap(t, find.text('Автоматически'));
    await tap(t, find.text('Отмена'));
    expect(client.requests, isEmpty);
    expect(client.saves, 0);
    expect(client.subscriptions.single, same(saved));
    client.profiles.add(
      const Profile('socks5://host.invalid:1080', 'Other', subscriptionId: 'a'),
    );
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(hint, findsNothing);
    client.profiles.removeLast();
    client.subscriptions[0] = sub;
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(hint, findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('review modes fit a 320 dp screen at double text scale', (
    tester,
  ) async {
    await mount(tester, sub.copyWith(lastUpdated: DateTime.utc(2026)));
    await tap(tester, review);
    const modes = [
      'Автоматически',
      'Только исходная ссылка',
      'Полный список Xray',
    ];
    for (final name in [...modes, modes.first]) {
      final chip = find.widgetWithText(ChoiceChip, name);
      await tap(tester, chip);
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
      expect(tester.getSize(chip).height, greaterThanOrEqualTo(48));
      expect(tester.getRect(chip).left, greaterThanOrEqualTo(0));
      expect(tester.getRect(chip).right, lessThanOrEqualTo(320));
      final label = tester.renderObject<RenderParagraph>(find.text(name));
      expect(label.didExceedMaxLines, isFalse, reason: name);
      expect(
        tester
            .widgetList<ChoiceChip>(find.byType(ChoiceChip))
            .where((choice) => choice.selected),
        hasLength(1),
      );
      expect(client.requests, isEmpty);
      expect(tester.takeException(), isNull);
    }
    await tap(tester, find.text('Отмена'));
    expect(client.saves, 0);
  });

  testWidgets('VLESS in another source or an opt-out never prefills Xray', (
    t,
  ) async {
    client.profiles.addAll([
      const Profile(
        'vless://test@other.invalid:443',
        'Another',
        subscriptionId: 'b',
      ),
      const Profile('socks5://host.invalid:1080', 'Here', subscriptionId: 'a'),
    ]);
    await mount(t, sub);
    expect(review, findsOneWidget);
    client.profiles[1] = const Profile(
      'vless://test@here.invalid:443',
      'Here',
      subscriptionId: 'a',
    );
    for (final source in [
      sub.copyWith(originalOnly: true),
      sub.copyWith(importFormat: SubscriptionFormat.xray),
      sub.copyWith(error: 'Подписка вернула HTTP 503.'),
    ]) {
      client.subscriptions[0] = source;
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.text('Сравнить с полным списком Xray'), findsNothing);
      await tap(t, review);
      expect(
        t
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isFalse,
      );
      await tap(t, find.text('Отмена'));
    }
    expect(client.requests, isEmpty);
  });

  testWidgets('compare twice and only apply the approved response', (
    tester,
  ) async {
    final source = sub.copyWith(lastUpdated: DateTime.utc(2026));
    client.profiles.addAll([
      for (final port in [1080, 1081])
        Profile(
          'socks5://example.invalid:$port',
          'Node',
          subscriptionId: sub.id,
        ),
    ]);
    await mount(tester, source);
    expect(find.text('Серверы · 2'), findsOneWidget);
    final button = find.widgetWithText(
      OutlinedButton,
      'Проверить ответ подписки',
    );
    expect(tester.getSize(button).height, greaterThanOrEqualTo(48));

    await tap(tester, review);
    expect(client.requests, isEmpty);
    expect(find.textContaining('Private/1'), findsNothing);
    expect(find.textContaining('private-token'), findsNothing);
    await tap(tester, find.text('Проверить'));
    expect(client.requests.single, (source, null));
    await tap(tester, find.text('Отмена'));
    expect(client.saves, 0);
    expect(client.subscriptions.single, same(source));

    await tap(tester, review);
    await tester.enterText(find.byType(TextField), 'Provider/2');
    await tester.pumpAndSettle();
    await tap(tester, find.text('Проверить'));
    expect(client.requests.last, (source, 'Provider/2'));
    expect(find.textContaining('Ранее — 2 · Получено — 188'), findsOneWidget);
    expect(find.textContaining('К импорту — 188'), findsOneWidget);
    expect(client.subscriptions.single, same(source));
    expect(client.saves, 0);
    await tap(tester, find.text('Сохранить'));
    expect(client.requests, hasLength(2));
    expect(client.saves, 1);
    expect(client.subscriptions.single.userAgent, 'Provider/2');
    expect(client.subscriptions.single.url, source.url);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('retry compares the new revision after a background refresh', (
    tester,
  ) async {
    final source = sub.copyWith(lastUpdated: DateTime.utc(2026));
    await mount(tester, source);
    await tap(tester, review);
    await tap(tester, find.text('Проверить'));
    final fresh = source.copyWith(lastUpdated: DateTime.utc(2026, 2));
    client.subscriptions[0] = fresh;
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tap(tester, find.text('Сохранить'));
    expect(client.saves, 0);
    expect(client.requests, hasLength(1));
    await tap(tester, find.text('Проверить'));
    expect(client.requests, [(source, null), (fresh, null)]);
    await tap(tester, find.text('Сохранить'));
    expect(client.saves, 1);
    expect(client.subscriptions.single.lastUpdated, fresh.lastUpdated);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets(
    'switching full Xray invalidates previous results until checked again',
    (tester) async {
      await mount(tester, sub.copyWith(lastUpdated: DateTime.utc(2026)));
      await tap(tester, review);
      await tap(tester, find.text('Проверить'));
      expect(client.formats, [null]);
      await tap(tester, find.text('Полный список Xray'));
      expect(find.text('Сохранить'), findsNothing);
      expect(client.formats, [null]);
      expect(client.subscriptions.single.fullXray, isFalse);
      await tap(tester, find.text('Проверить'));
      expect(client.formats, [null, true]);
      await tap(tester, find.text('Сохранить'));
      expect(client.subscriptions.single.fullXray, isTrue);
      expect(client.requests, hasLength(2));
      await tap(tester, review);
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isTrue,
      );
      await tap(tester, find.text('Только исходная ссылка'));
      await tap(tester, find.text('Отмена'));
      expect(client.subscriptions.single.fullXray, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  for (final change in ['removed and added again', 'agent', 'URL', 'format']) {
    testWidgets('review cannot retarget a saved source after $change', (
      tester,
    ) async {
      final source = sub.copyWith(lastUpdated: DateTime.utc(2026));
      await mount(tester, source);
      await tap(tester, review);
      await tester.enterText(find.byType(TextField), 'Override/1');
      if (change == 'removed and added again') {
        client.subscriptions.clear();
        client.notifyListeners();
        client.subscriptions.add(source.copyWith());
      } else if (change == 'format') {
        client.subscriptions[0] = source.copyWith(fullXray: true);
      } else if (change == 'URL') {
        client.subscriptions[0] = const Subscription(
          id: 'a',
          title: 'Север',
          url: 'https://other.invalid/new',
          userAgent: 'Private/1',
        );
      } else {
        client.subscriptions[0] = source.copyWith(userAgent: 'New/1');
      }
      client.notifyListeners();
      await tester.pumpAndSettle();
      await tap(tester, find.text('Проверить'));
      expect(client.requests, isEmpty);
      expect(client.saves, 0);
      expect(find.textContaining('other.invalid'), findsNothing);
      expect(find.textContaining('Private/1'), findsNothing);
      await tap(tester, find.text('Отмена'));
    });
  }

  testWidgets(
    'review old profiles without lastUpdated and identify smaller replies',
    (tester) async {
      client.profiles.add(
        Profile(
          'socks5://example.invalid:1080',
          'Node',
          subscriptionId: sub.id,
        ),
      );
      await mount(tester, sub);
      expect(review, findsOneWidget);
      for (final action in ['Автообновление', 'Обновление']) {
        client.subscriptions[0] = sub.copyWith(
          error:
              '$action получило меньше серверов (2 вместо 188). '
              'Проверьте ответ подписки.',
        );
        client.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.textContaining('2 вместо 188'), findsOneWidget);
        expect(find.textContaining('Прежний список сохранён'), findsOneWidget);
      }
      expect(client.requests, isEmpty);
      await tap(tester, review);
      expect(find.byType(Dialog), findsOneWidget);
    },
  );

  testWidgets('offer review after a failure, disable during refresh', (
    tester,
  ) async {
    await mount(tester, sub);
    expect(review, findsNothing);
    expect(find.text('Обновить'), findsOneWidget);
    client.subscriptions[0] = sub.copyWith(error: 'HTTP 403');
    client.updatingSubscriptions.add(sub.id);
    client.notifyListeners();
    await tester.pumpAndSettle();
    final button = find.widgetWithText(
      OutlinedButton,
      'Проверить ответ подписки',
    );
    expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
    client.updatingSubscriptions.clear();
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tap(tester, review);
    expect(find.byType(Dialog), findsOneWidget);
    await tap(tester, find.text('Отмена'));
    expect(client.requests, isEmpty);
  });

  testWidgets('no review for an insecure source', (tester) async {
    await mount(
      tester,
      const Subscription(
        id: 'b',
        title: 'Юг',
        url: 'http://example.invalid',
        error: 'HTTP 403',
      ),
    );
    expect(review, findsNothing);
  });
}
