import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

import 'support/arena_fonts.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      );
  final updates = <Completer<Subscription?>>[];
  int saves = 0;

  void replaceSource(Subscription replacement) {
    subscriptions[0] = replacement;
    notifyListeners();
  }

  @override
  Future<void> updateSubscription(String id) async {
    final request = Completer<Subscription?>();
    updates.add(request);
    updatingSubscriptions.add(id);
    notifyListeners();
    try {
      final result = await request.future;
      if (result == null) return;
      subscriptions[subscriptions.indexWhere((s) => s.id == id)] = result;
      if (result.error.isNotEmpty) throw FormatException(result.error);
    } finally {
      updatingSubscriptions.remove(id);
      notifyListeners();
    }
  }

  @override
  Future<void> configureSubscription(
    String id, {
    String? title,
    String? userAgent,
    bool? autoUpdate,
    int? intervalMinutes,
  }) async {
    saves++;
    final index = subscriptions.indexWhere((s) => s.id == id);
    subscriptions[index] = subscriptions[index].copyWith(
      title: title,
      userAgent: userAgent,
      autoUpdate: autoUpdate,
      intervalMinutes: intervalMinutes,
    );
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadArenaFonts);
  const summary = 'Импортировано 2 из 2. Пропущено дублей 0.';
  const source = Subscription(
    id: 'a',
    title: 'Север',
    url: 'https://provider.invalid/private-token',
    importSummary: summary,
    autoUpdate: true,
  );
  late _Client client;
  Future<void> mount(
    WidgetTester tester, {
    double scale = 1,
    Subscription sub = source,
  }) async {
    client = _Client()..state = 'disconnected';
    client.subscriptions.add(sub);
    client.profiles.add(
      const Profile(
        'socks5://example.invalid:1080',
        'Manual',
        subscriptionId: 'a',
      ),
    );
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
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

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> input(WidgetTester tester, String label, String value) async {
    final target = find.widgetWithText(TextFormField, label);
    await tester.ensureVisible(target);
    await tester.enterText(target, value);
    await tester.pumpAndSettle();
  }

  final settings = find.byTooltip('Настройки подписки');
  final save = find.text('Сохранить');
  final refresh = find.text('Обновить');
  final scheduleSwitch = find
      .widgetWithText(SwitchListTile, 'Автообновление')
      .last;
  Finder preset(int minutes) => find.byKey(ValueKey('interval-$minutes'));

  testWidgets(
    'a saved schedule is visible and editing it never exposes the URL',
    (tester) async {
      await mount(tester);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      await tap(tester, settings);
      expect(tester.widget<SwitchListTile>(scheduleSwitch).value, isTrue);
      expect(preset(360).hitTestable(), findsOneWidget);
      expect(find.text('360'), findsOneWidget);
      expect(find.textContaining('private-token'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('private-token')), findsNothing);
      if (Platform.isLinux) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/mobile-subscription-schedule.png'),
        );
      }
      expect(client.saves, 0);
      expect(client.updates, isEmpty);
    },
  );

  testWidgets(
    'preset and automatic mode save together after explicit consent',
    (tester) async {
      await mount(
        tester,
        scale: 2,
        sub: source.copyWith(autoUpdate: false, intervalMinutes: 45),
      );
      await tap(tester, settings);
      for (final minutes in [60, 120, 360, 720, 1440]) {
        expect(
          tester.getSize(preset(minutes)).shortestSide,
          greaterThanOrEqualTo(48),
        );
      }
      await tap(tester, preset(720));
      expect(tester.widget<SwitchListTile>(scheduleSwitch).value, isFalse);
      await tap(tester, scheduleSwitch);
      expect(find.text('720'), findsOneWidget);
      expect(client.saves, 0);
      expect(client.updates, isEmpty);
      await tap(tester, save);
      expect(client.saves, 1);
      expect(client.subscriptions.single.autoUpdate, isTrue);
      expect(client.subscriptions.single.intervalMinutes, 720);
      expect(client.updates, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'custom minutes override a preset and cancel keeps the old schedule',
    (tester) async {
      await mount(tester);
      await tap(tester, settings);
      await tap(tester, preset(1440));
      await tap(tester, scheduleSwitch);
      await tap(tester, find.text('Отмена'));
      expect(client.saves, 0);
      expect(client.subscriptions.single.autoUpdate, isTrue);
      await tap(tester, settings);
      await input(tester, 'Интервал, мин', '14');
      await tap(tester, save);
      expect(find.textContaining('от 15 до 10 080'), findsOneWidget);
      await tap(tester, preset(120));
      expect(find.textContaining('от 15 до 10 080'), findsNothing);
      await input(tester, 'Интервал, мин', '90');
      await tap(tester, save);
      expect(client.saves, 1);
      expect(client.subscriptions.single.intervalMinutes, 90);
      expect(client.subscriptions.single.autoUpdate, isTrue);
      expect(client.updates, isEmpty);
    },
  );

  testWidgets('stale schedule cannot override another auto update decision', (
    tester,
  ) async {
    await mount(tester);
    await tap(tester, settings);
    await tap(tester, preset(60));
    client.replaceSource(source.copyWith(autoUpdate: false));
    await tester.pumpAndSettle();
    await tap(tester, save);
    expect(find.textContaining('Подписка изменилась'), findsOneWidget);
    expect(client.saves, 0);
    expect(client.subscriptions.single.autoUpdate, isFalse);
    expect(client.subscriptions.single.intervalMinutes, source.intervalMinutes);
  });

  testWidgets('manual counts, summary and confirmed refresh stay distinct', (
    tester,
  ) async {
    await mount(tester);
    expect(find.text('Серверы · 1'), findsOneWidget);
    expect(find.text(summary), findsOneWidget);
    expect(find.textContaining('формата подписки и User-Agent'), findsNothing);
    await tap(tester, find.text('Как считается число серверов'));
    expect(
      find.textContaining('формата подписки и User-Agent'),
      findsOneWidget,
    );
    await tap(tester, find.text('Как считается число серверов'));
    expect(client.updates, isEmpty);
    expect(find.textContaining('private-token'), findsNothing);
    await tap(tester, refresh);
    expect(find.text('Обновление…'), findsOneWidget);
    final settingsButton = find.widgetWithText(ListTile, 'Изменить');
    expect(tester.widget<ListTile>(settingsButton).onTap, isNull);
    const result = 'Импортировано 3 из 4. Пропущено дублей 1.';
    client.updates.single.complete(
      source.copyWith(
        lastUpdated: DateTime.utc(2026, 1, 1),
        importSummary: result,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Подписка обновлена. $result'), findsOneWidget);
    expect(find.text(result), findsOneWidget);
    expect(find.text(summary), findsNothing);
    expect(client.saves, 0);
  });

  testWidgets('JSON failure keeps last format and never echoes provider data', (
    tester,
  ) async {
    await mount(
      tester,
      sub: source.copyWith(
        importFormat: SubscriptionFormat.encodedXray,
        error: 'Импорт отменён. JSON-профиль 157 из 188 содержит ${source.url}',
      ),
    );
    expect(find.textContaining('157 из 188'), findsOneWidget);
    expect(find.text('Формат ответа · JSON Xray в Base64'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    expect(find.text('Последний успешный импорт'), findsOneWidget);
  });

  testWidgets('failure and no-op never claim an update or expose data', (
    tester,
  ) async {
    await mount(tester);
    await tap(tester, refresh);
    client.updates.single.complete(null);
    await tester.pumpAndSettle();
    expect(find.text('Обновление не подтверждено.'), findsOneWidget);
    await tap(tester, refresh);
    client.updates.last.complete(
      source.copyWith(error: 'Подписка вернула HTTP 403. ${source.url}'),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('HTTP 403'), findsWidgets);
    expect(find.text('Последний успешный импорт'), findsOneWidget);
    expect(find.text(summary), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    expect(find.textContaining('Подписка обновлена'), findsNothing);
  });

  testWidgets(
    'large-text dialog validates and saves only intentional changes',
    (tester) async {
      await mount(tester, scale: 2);
      expect(
        tester.getSize(find.widgetWithText(ListTile, 'Изменить')).shortestSide,
        greaterThanOrEqualTo(48),
      );
      expect(find.text('Название и интервал обновления'), findsOneWidget);
      await tap(tester, find.text('Изменить'));
      expect(find.text('Velum/0.2'), findsOneWidget);
      await input(tester, 'Название', 'Дом');
      tester.view.viewInsets = const FakeViewPadding(bottom: 240);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      await input(tester, 'Интервал, мин', '14');
      await tap(tester, save);
      expect(find.textContaining('от 15 до 10 080'), findsOneWidget);
      expect(client.saves, 0);
      await input(tester, 'Интервал, мин', '10080');
      await input(tester, 'User-Agent', 'Bearer synthetic');
      await tap(tester, save);
      expect(client.saves, 0);
      await input(tester, 'User-Agent', 'Velum/0.2 (lab)');
      await tap(tester, save);
      expect(client.saves, 1);
      final sub = client.subscriptions.single;
      expect(sub.title, 'Дом');
      expect(sub.userAgent, 'Velum/0.2 (lab)');
      expect(sub.intervalMinutes, 10080);
      expect(sub.autoUpdate, isTrue);
      expect(sub.url, source.url);
      expect(client.updates, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('opening settings and saving unchanged fields makes no request', (
    tester,
  ) async {
    await mount(tester, sub: source.copyWith(userAgent: 'Velum/0.2 (lab)'));
    await tap(tester, settings);
    await tap(tester, save);
    expect(client.updates, isEmpty);
    expect(client.saves, 0);
    expect(client.subscriptions.single.userAgent, 'Velum/0.2 (lab)');
  });

  testWidgets(
    'cancel and concurrent changes leave the subscription untouched',
    (tester) async {
      await mount(
        tester,
        sub: source.copyWith(
          title: source.url,
          userAgent: 'Bearer private-token',
        ),
      );
      expect(find.textContaining('private-token'), findsNothing);
      await tap(tester, settings);
      expect(find.textContaining('private-token'), findsNothing);
      await input(tester, 'Название', 'A');
      client.subscriptions[0] = source.copyWith(title: 'Изменено');
      client.notifyListeners();
      await tester.pumpAndSettle();
      await tap(tester, save);
      expect(find.textContaining('Подписка изменилась'), findsOneWidget);
      await tap(tester, find.text('Отмена'));
      expect(client.saves, 0);
      expect(client.updates, isEmpty);
      expect(client.subscriptions.single.title, 'Изменено');
    },
  );
}
