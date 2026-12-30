import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      ) {
    state = 'disconnected';
    for (final id in ['a', 'b', 'c']) {
      subscriptions.add(
        Subscription(
          id: id,
          title: id == 'c' ? 'Запад' : 'Север',
          url: 'https://example.invalid/private-$id',
          lastUpdated: DateTime.utc(2026, 12, 1),
          autoUpdate: id == 'b',
          upload: id == 'a' ? 100 : null,
          download: id == 'a' ? 200 : null,
          total: id == 'a' ? 1024 : null,
        ),
      );
    }
    for (var i = 0; i < 190; i++) {
      profiles.add(
        Profile(
          'socks5://192.0.2.1:${1000 + i}',
          'Server $i',
          id: 'node-$i',
          subscriptionId: i < 188
              ? 'a'
              : i == 188
              ? 'b'
              : 'c',
        ),
      );
    }
  }

  final requests = <String>[];

  @override
  Future<void> updateSubscription(String id) async {
    requests.add(id);
    final index = subscriptions.indexWhere((s) => s.id == id);
    subscriptions[index] = subscriptions[index].copyWith(
      lastUpdated: DateTime.utc(2026, 12, 2),
    );
    notifyListeners();
  }

  @override
  Future<void> configureSubscription(
    String id, {
    String? title,
    String? userAgent,
    bool? autoUpdate,
    int? intervalMinutes,
  }) async {
    final index = subscriptions.indexWhere((s) => s.id == id);
    subscriptions[index] = subscriptions[index].copyWith(
      intervalMinutes: intervalMinutes,
    );
    notifyListeners();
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

  late _Client client;
  Future<void> mount(
    WidgetTester t, {
    double scale = 1,
    _Client? fixture,
  }) async {
    client = fixture ?? _Client();
    addTearDown(client.dispose);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = scale == 1
        ? const Size(390, 844)
        : const Size(320, 568);
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    await t.tap(find.byType(NavigationDestination).at(2));
    await t.pumpAndSettle();
  }

  Finder inCard(String id, Finder target) =>
      find.descendant(of: find.byKey(ValueKey(id)), matching: target);
  Future<void> tap(WidgetTester t, Finder target) async {
    await Scrollable.ensureVisible(t.element(target), alignment: .5);
    await t.pumpAndSettle();
    await t.tap(target.hitTestable());
    await t.pumpAndSettle();
  }

  testWidgets('Subscription cards show traffic and update modes without URLs', (
    t,
  ) async {
    const gib = 1 << 30;
    final demo = _Client();
    demo.subscriptions
      ..removeLast()
      ..[0] = demo.subscriptions.first.copyWith(
        title: 'Северное сияние',
        upload: 2 * gib,
        download: 16 * gib,
        total: 100 * gib,
      )
      ..[1] = demo.subscriptions[1].copyWith(title: 'Балтика');
    for (var i = 0; i < demo.subscriptions.length; i++) {
      demo.subscriptions[i] = demo.subscriptions[i].copyWith(
        lastUpdated: DateTime(2026, 12, 1, 3),
      );
    }
    demo.profiles.removeRange(12, 188);
    demo.profiles.removeLast();
    await mount(t, fixture: demo);
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    expect(inCard('a', find.text('Обновление вручную')), findsOneWidget);
    expect(inCard('b', find.text('Авто · 360 мин.')), findsOneWidget);
    for (final action in ['Обновить', 'Управление']) {
      expect(inCard('a', find.text(action)).hitTestable(), findsOneWidget);
    }
    for (final title in ['Северное сияние', 'Балтика']) {
      expect(find.text(title).hitTestable(), findsOneWidget);
    }
    expect(find.textContaining('private-'), findsNothing);
    expect(find.bySemanticsLabel(RegExp('private-')), findsNothing);
    if (Platform.isLinux) {
      await expectLater(
        find.byType(MobileApp),
        matchesGoldenFile('goldens/mobile-subscription-cards.png'),
      );
    }
  });

  testWidgets(
    'namesakes fit together and management edits the second source only',
    (t) async {
      await mount(t);
      expect(find.text('№1 Север').hitTestable(), findsOneWidget);
      expect(find.text('№2 Север').hitTestable(), findsOneWidget);
      expect(find.text('Серверы · 188').hitTestable(), findsOneWidget);
      expect(find.text('Удалить подписку'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('private-')), findsNothing);
      await t.tap(inCard('b', find.text('Управление')).hitTestable());
      await t.pumpAndSettle();
      expect(find.text('№2 Север'), findsOneWidget);
      expect(find.text('№1 Север'), findsNothing);
      expect(find.text('Удалить подписку'), findsOneWidget);
      await tap(t, find.text('Ссылка подписки'));
      expect(find.text('Ссылка скрыта'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await tap(t, find.text('Название и интервал обновления'));
      await t.enterText(
        find.widgetWithText(TextFormField, 'Интервал, мин'),
        '90',
      );
      await tap(t, find.text('Сохранить'));
      await t.pageBack();
      await t.pumpAndSettle();
      expect(client.subscriptions.first.intervalMinutes, isNot(90));
      expect(client.subscriptions[1].intervalMinutes, 90);
      expect(inCard('b', find.text('Авто · 90 мин.')), findsOneWidget);
      expect(client.requests, isEmpty);
    },
  );

  testWidgets(
    'failed source opens review without fetching or leaking diagnostics',
    (t) async {
      await mount(t);
      client.subscriptions[0] = client.subscriptions[0].copyWith(
        error: 'Подписка вернула HTTP 403. private-response',
      );
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(find.textContaining('HTTP 403'), findsOneWidget);
      final check = find.text('Проверить ответ подписки');
      expect(check, findsOneWidget);
      await tap(t, check);
      expect(
        find.textContaining('Последнее обновление отклонено.'),
        findsOneWidget,
      );
      expect(find.textContaining('private-'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('private-')), findsNothing);
      await tap(t, find.text('Отмена'));
      expect(client.requests, isEmpty);
      expect(client.profiles, hasLength(190));
    },
  );

  testWidgets(
    'checked revisions refresh once, skipping replacements and unchecked sources',
    (t) async {
      await mount(t);
      const choose = 'Выбрать подписки для обновления';
      await t.tap(find.byTooltip(choose));
      await t.pumpAndSettle();
      await tap(t, inCard('a', find.byType(CheckboxListTile)));
      await tap(t, inCard('b', find.byType(CheckboxListTile)));
      expect(find.text('Обновить выбранные (2)'), findsOneWidget);
      client.subscriptions[0] = const Subscription(
        id: 'a',
        title: 'Север',
        url: 'https://replacement.invalid',
      );
      client.notifyListeners();
      await t.pumpAndSettle();
      final submit = find.text('Обновить выбранные (1)');
      await t.tap(submit);
      await t.tap(submit);
      await t.pumpAndSettle();
      expect(client.requests, ['b']);
      expect(find.byTooltip(choose), findsOneWidget);
    },
  );

  testWidgets(
    '320dp at 2x keeps the selection action pinned and search scoped',
    (t) async {
      await mount(t, scale: 2);
      await t.enterText(find.byType(TextField), 'Север');
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('Выбрать подписки для обновления'));
      await t.pumpAndSettle();
      for (final id in ['a', 'b']) {
        final tile = inCard(id, find.byType(CheckboxListTile));
        await t.scrollUntilVisible(
          tile,
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tap(t, tile);
      }
      final submit = find.widgetWithText(FilledButton, 'Обновить (2)');
      expect(t.getSize(submit).height, lessThan(90));
      await t.tap(submit.hitTestable());
      await t.pumpAndSettle();
      expect(client.requests, ['a', 'b']);
      expect(find.text('Север'), findsOneWidget);
      expect(client.selected, 0);
      expect(t.takeException(), isNull);
    },
  );
}
