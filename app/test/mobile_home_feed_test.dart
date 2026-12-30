import 'dart:io';

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';
import 'package:velum/xray_subscription.dart' show subscriptionTransportDigest;

class _Client extends VelumClient {
  _Client({int first = 193, int second = 0})
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected service request'),
      ) {
    state = 'disconnected';
    for (final (id, count) in [('one', first), ('two', second)]) {
      if (count == 0) continue;
      subscriptions.add(
        Subscription(
          id: id,
          title: 'Север',
          url: 'https://feed.invalid/private-$id',
          fullXray: true,
          importFormat: SubscriptionFormat.xray,
        ),
      );
      for (var i = 0; i < count; i++) {
        final city = [
          'Хельсинки',
          'Амстердам',
          'Лиссабон',
          'Вена',
          'Прага',
        ][i % 5];
        final transport = i.isEven ? 'xhttp' : 'tcp';
        final host = '$id-$i.invalid';
        profiles.add(
          parseProfile(
            'vless://11111111-1111-4111-8111-111111111111@$host:443?security=tls&type=$transport&sni=front-$i.invalid#$city ${i + 1}',
            subscriptionId: id,
          ),
        );
      }
    }
  }

  final choices = <int>[];
  final updates = <String>[];
  @override
  Future<void> updateSubscription(String id) async => updates.add(id);

  @override
  final RouteCatalog routeCatalog = {
    'geoip': {'ru'},
    'geosite': {'epicgames'},
  };

  @override
  Future<void> select(int index) async {
    choices.add(index);
    selected = index;
    notifyListeners();
  }
}

// The list becomes visible underneath the import result on compact Android
// devices. Exercise the real home scaffold, including its bottom navigation.
class _AddingClient extends _Client {
  _AddingClient(this.partial, {this.secondSource = false})
    : super(first: secondSource ? 2 : 0);
  final bool partial;
  final bool secondSource;
  @override
  String? discoveryMessage(Subscription source) => secondSource
      ? null
      : partial
      ? 'Список Xray не принят. Подписка вернула HTTP 503.'
      : 'Найден и сохранён расширенный список Xray.';

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    final id = 'sub-${stableId(text)}';
    final count = secondSource ? 2 : (partial ? 4 : 193);
    lastImportSummary = 'Импортировано $count из $count. Пропущено дублей 0.';
    for (var i = 0; i < count; i++) {
      profiles.add(
        parseProfile(
          'vless://11111111-1111-4111-8111-111111111111@192.0.2.1:443?security=tls&type=tcp&sni=front$i.invalid#Node$i',
          subscriptionId: id,
        ),
      );
    }
    subscriptions.add(
      Subscription(
        id: id,
        title: secondSource ? 'Север' : 'VelumLab',
        url: text,
        fullXray: !partial,
        lastUpdated: DateTime.utc(2026, 1, 1),
        importFormat: partial
            ? SubscriptionFormat.encodedLinks
            : SubscriptionFormat.xray,
        importSummary: lastImportSummary,
        autoTransports: {
          if (!partial && !secondSource)
            for (final p in profiles.take(191))
              subscriptionTransportDigest(p.providerUri),
        },
      ),
    );
    notifyListeners();
  }
}

void main() {
  setUpAll(() async {
    for (final (family, fonts) in [
      (
        'ArenaSans',
        ['assets/fonts/NotoSans-Regular.ttf', 'assets/fonts/NotoSans-Bold.ttf'],
      ),
      ('ArenaMono', ['assets/fonts/NotoSansMono-Regular.ttf']),
      ('MaterialIcons', ['fonts/MaterialIcons-Regular.otf']),
    ]) {
      final loader = FontLoader(family);
      for (final font in fonts) {
        loader.addFont(rootBundle.load(font));
      }
      await loader.load();
    }
  });

  final feed = find.byKey(const ValueKey('home-feed'));
  final surface = find.byKey(const ValueKey('home-capture'));
  final power = find.byKey(const ValueKey('arena-power'));
  final selected = find.byKey(const ValueKey('quick-server'));
  final receipt = find.byKey(const ValueKey('mobile-import-receipt'));

  Future<void> mount(
    WidgetTester t,
    _Client client, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    addTearDown(client.dispose);
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.view.padding = const FakeViewPadding(top: 24, bottom: 20);
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('home-capture'),
        child: MobileApp(client: client),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    expect(target.hitTestable(), findsOneWidget);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets(
    'Home imports a private provider with automatic discovery selected',
    (t) async {
      final client = _AddingClient(false);
      await mount(t, client);
      await tap(t, find.byTooltip('Добавить сервер или подписку'));
      final input = find.byKey(const ValueKey('arena-import-input'));
      await t.enterText(input, 'https://feed.invalid/private-sample');
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      expect(t.widget<TextField>(input).controller!.text, isEmpty);
      expect(find.textContaining('private-sample'), findsNothing);
      final automatic = find.widgetWithText(ChoiceChip, 'Автоматически');
      expect(t.widget<ChoiceChip>(automatic).selected, isTrue);
      expect(automatic.hitTestable(), findsOneWidget);
      final add = find.text('Добавить провайдера');
      expect(add.hitTestable(), findsOneWidget);
      expect(client.profiles, isEmpty);
      if (Platform.isLinux) {
        await expectLater(
          surface,
          matchesGoldenFile('goldens/mobile-provider-import.png'),
        );
      }
      await tap(t, add);
      expect(client.profiles, hasLength(193));
      expect(client.subscriptions.single.fullXray, isTrue);
      expect(find.byType(Dialog), findsNothing);
    },
  );

  testWidgets('Home opens the second imported source above navigation', (
    t,
  ) async {
    final client = _AddingClient(false, secondSource: true);
    final active = client.profiles.first;
    await mount(t, client, size: const Size(360, 640));
    t.view.padding = const FakeViewPadding(top: 24, bottom: 48);
    await t.pumpAndSettle();
    await tap(t, find.byTooltip('Добавить сервер или подписку'));
    await t.enterText(
      find.byKey(const ValueKey('arena-import-input')),
      'https://feed.invalid/list2',
    );
    await t.pumpAndSettle();
    final add = find.text('Добавить провайдера');
    await t.ensureVisible(add);
    await t.pumpAndSettle();
    await t.tap(add);
    await t.pump();
    await t.pump(const Duration(milliseconds: 40));
    // The protected import route is still on top during the reverse
    // animation. Its modal barrier cannot expose the result to TalkBack.
    expect(find.byType(SnackBar), findsNothing);
    expect(receipt, findsNothing);
    await t.pumpAndSettle();
    final open = find.text('Открыть серверы подписки');
    expect(open.hitTestable(), findsOneWidget);
    expect(find.bySemanticsLabel('Открыть серверы подписки'), findsOneWidget);
    expect(
      find.descendant(of: receipt, matching: find.text('№2 Север')),
      findsOneWidget,
    );
    expect(selected.hitTestable(), findsOneWidget);
    expect(
      t.getRect(selected).bottom,
      lessThanOrEqualTo(t.getRect(receipt).top),
    );
    await t.tap(open);
    await t.pumpAndSettle();
    expect(receipt, findsNothing);
    expect(find.text('Node0'), findsOneWidget);
    expect(find.text(active.name), findsNothing);
    expect(client.profiles[client.selected], same(active));
    expect(t.takeException(), isNull);
  });

  for (final partial in [true, false]) {
    testWidgets(
      'Android import shows ${partial ? "a retry" : "the server picker"} above navigation',
      (t) async {
        final client = _AddingClient(partial);
        await mount(t, client, size: const Size(360, 640));
        t.view.padding = const FakeViewPadding(top: 24, bottom: 48);
        await t.pumpAndSettle();
        await tap(t, find.byTooltip('Добавить сервер или подписку'));
        await t.enterText(
          find.byKey(const ValueKey('arena-import-input')),
          'https://feed.invalid/list',
        );
        await t.pumpAndSettle();
        await tap(t, find.text('Добавить провайдера'));
        final message = client.discoveryMessage(client.subscriptions.single)!;
        expect(find.textContaining(message), findsOneWidget);
        expect(
          find.bySemanticsLabel(RegExp(RegExp.escape(message))),
          findsOneWidget,
        );
        expect(power, findsOneWidget);
        expect(selected, findsOneWidget);
        expect(selected.hitTestable(), findsOneWidget);
        expect(
          t.getRect(selected).bottom,
          lessThanOrEqualTo(t.getRect(receipt).top),
        );
        if (partial) {
          expect(
            find.text('Проверить полный список').hitTestable(),
            findsOneWidget,
          );
          await t.tap(find.text('Проверить полный список'));
          await t.pumpAndSettle();
          expect(receipt, findsNothing);
          expect(find.text('Проверить ответ'), findsOneWidget);
        } else {
          await t.tap(selected);
          await t.pumpAndSettle();
          expect(find.text('Выбор сервера'), findsOneWidget);
        }
      },
    );
  }

  testWidgets('Retry stays reachable while Android accessibility reconnects', (
    t,
  ) async {
    final client = _AddingClient(true);
    await mount(t, client, size: const Size(360, 640));
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tap(t, find.byTooltip('Добавить сервер или подписку'));
    await t.enterText(
      find.byKey(const ValueKey('arena-import-input')),
      'https://feed.invalid/list',
    );
    await t.pumpAndSettle();
    await tap(t, find.text('Добавить провайдера'));

    final action = find.text('Проверить полный список');
    final node = t.getSemantics(action).id;
    for (final enabled in [true, false, true, false]) {
      t.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(accessibleNavigation: enabled);
      await t.pump(const Duration(seconds: 4));
      expect(t.getSemantics(action).id, node);
      expect(action.hitTestable(), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('HTTP 503')), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('Импортировано 4 из 4')),
        findsOneWidget,
      );
      expect(selected.hitTestable(), findsOneWidget);
      expect(power.hitTestable(), findsOneWidget);
    }
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(receipt, findsNothing);
    expect(client.profiles, hasLength(4));
    expect(t.takeException(), isNull);
  });

  for (final cover in ['keyboard', 'dialog', 'background']) {
    testWidgets('Import retry stays available after $cover hides it', (
      t,
    ) async {
      final client = _AddingClient(true);
      await mount(t, client, size: const Size(360, 640));
      await tap(t, find.byTooltip('Добавить сервер или подписку'));
      await t.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        'https://feed.invalid/list',
      );
      await t.pumpAndSettle();
      await tap(t, find.text('Добавить провайдера'));
      expect(receipt, findsOneWidget);
      final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
      switch (cover) {
        case 'keyboard':
          t.view.viewInsets = const FakeViewPadding(bottom: 260);
        case 'dialog':
          showDialog<void>(
            context: t.element(receipt),
            builder: (_) => const AlertDialog(title: Text('Подтверждение')),
          );
        case 'background':
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      }
      await t.pumpAndSettle();
      if (cover == 'keyboard') expect(receipt, findsNothing);
      await t.pump(const Duration(seconds: 30));
      switch (cover) {
        case 'keyboard':
          t.view.resetViewInsets();
        case 'dialog':
          navigator.pop();
        case 'background':
          t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      await t.pumpAndSettle();
      expect(receipt, findsOneWidget);
      await tap(t, find.text('Проверить полный список'));
      expect(find.text('Проверить ответ'), findsOneWidget);
      expect(receipt, findsNothing);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('A result can be dismissed early at large font size', (t) async {
    final client = _AddingClient(true);
    await mount(t, client, size: const Size(320, 568), scale: 1.6);
    await tap(t, find.byTooltip('Добавить сервер или подписку'));
    await t.enterText(
      find.byKey(const ValueKey('arena-import-input')),
      'https://feed.invalid/list',
    );
    await t.pumpAndSettle();
    await tap(t, find.text('Добавить провайдера'));
    final close = find.byTooltip('Скрыть результат импорта');
    expect(close.hitTestable(), findsOneWidget);
    expect(t.getSize(close).shortestSide, greaterThanOrEqualTo(48));
    await t.ensureVisible(find.text('Проверить полный список'));
    await t.pumpAndSettle();
    expect(find.text('Проверить полный список').hitTestable(), findsOneWidget);
    await tap(t, close);
    expect(receipt, findsNothing);
    expect(selected.hitTestable(), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('Named provider Auto on Home, no probes before a choice', (
    t,
  ) async {
    final client = _Client();
    const group = 'Север | Авто';
    client.subscriptions[0] = client.subscriptions.single.copyWith(
      autoTitle: group,
      autoTransports: {
        for (final p in client.profiles.take(191))
          subscriptionTransportDigest(p.providerUri),
      },
    );
    await mount(t, client);
    final row = find.text(group);
    expect(row.hitTestable(), findsOneWidget);
    final button = find.ancestor(of: row, matching: find.byType(ListTile));
    expect(t.getSize(button).height, greaterThanOrEqualTo(48));
    expect(find.text('Все серверы · 193').hitTestable(), findsOneWidget);
    expect(find.byKey(ObjectKey(client.profiles.last)), findsNothing);
    expect(find.textContaining('private-'), findsNothing);
    if (Platform.isLinux) {
      await expectLater(
        surface,
        matchesGoldenFile('goldens/mobile-provider-auto.png'),
      );
    }
    await tap(t, row);
    expect(
      find.text('Серверов в группе Auto провайдера · 191'),
      findsOneWidget,
    );
    expect(find.text('Только TCP').hitTestable(), findsOneWidget);
    expect(find.text('Проверить через серверы').hitTestable(), findsOneWidget);
    await tap(t, find.text('Отмена'));
    expect(row.hitTestable(), findsOneWidget);
    expect(client.selected, 0);
    expect(client.choices, isEmpty);
    expect(client.pinging, isFalse);
    expect(t.takeException(), isNull);
  });

  testWidgets('Home renders just the visible start of a full 193-server feed', (
    t,
  ) async {
    final client = _Client();
    await mount(t, client);
    expect(find.text('Все серверы · 193').hitTestable(), findsOneWidget);
    expect(
      find.text('Серверов в подписке · 193').hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('home-manage-one')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.byKey(ObjectKey(client.profiles[5])).hitTestable(),
      findsOneWidget,
    );
    expect(find.byKey(ObjectKey(client.profiles.last)), findsNothing);
    expect(find.byType(ListTile).evaluate().length, lessThan(20));
    expect(find.textContaining('private-'), findsNothing);
    expect(find.textContaining('11111111'), findsNothing);
    if (Platform.isLinux) {
      await expectLater(
        surface,
        matchesGoldenFile('goldens/mobile-home-feed.png'),
      );
    }
    final row = find.byKey(ObjectKey(client.profiles[189]));
    await t.dragUntilVisible(
      row,
      feed,
      const Offset(0, -430),
      maxIteration: 40,
    );
    await t.pumpAndSettle();
    expect(power.hitTestable(), findsNothing);
    expect(find.text('Все серверы · 193').hitTestable(), findsOneWidget);
    final point = t.getCenter(row);
    await t.tapAt(point);
    await t.tapAt(point);
    await t.pump(const Duration(milliseconds: 350));
    await t.pumpAndSettle();
    expect(client.choices, [189]);
    expect(client.running, isFalse);
    expect(power.hitTestable(), findsOneWidget);
    expect(
      find
          .descendant(
            of: selected,
            matching: find.text('SNI · front-189.invalid'),
          )
          .hitTestable(),
      findsOneWidget,
    );
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'Collapse and manage the second matching source, keeping the active selection',
    (t) async {
      final client = _Client(first: 188, second: 2);
      await mount(t, client);
      final collapse = find.byTooltip('Свернуть · №1 Север');
      expect(t.getSize(collapse).shortestSide, greaterThanOrEqualTo(48));
      await tap(t, collapse);
      client.notifyListeners();
      await t.pump();
      expect(find.byKey(ObjectKey(client.profiles[1])), findsNothing);
      final manage = find.byTooltip('Управление подпиской · №2 Север');
      expect(t.getSize(manage).shortestSide, greaterThanOrEqualTo(48));
      await tap(t, manage);
      expect(find.text('№2 Север'), findsOneWidget);
      expect(find.text('Ссылка подписки'), findsOneWidget);
      expect(find.text('Удалить подписку'), findsOneWidget);
      expect(find.text('Серверы · 2'), findsOneWidget);
      expect(find.textContaining('private-'), findsNothing);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(client.choices, isEmpty);
      await tap(t, find.byKey(ObjectKey(client.profiles.last)));
      expect(client.choices, [189]);
      // Jumping back to the top must suppress accidental taps until the
      // original double-tap window closes, even if the new header is ready.
      expect(find.byTooltip('Свернуть · №2 Север'), findsOneWidget);
      await t.pump(kDoubleTapTimeout);
      expect(
        find.byTooltip('Свернуть · №2 Север').hitTestable(),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Collapse all keeps selection and actions scoped to each provider',
    (t) async {
      final client = _Client(first: 188, second: 2);
      await mount(t, client);
      await tap(t, find.text('Свернуть все'));
      expect(selected.hitTestable(), findsOneWidget);
      expect(find.byKey(ObjectKey(client.profiles[1])), findsNothing);
      expect(find.byKey(ObjectKey(client.profiles.last)), findsNothing);
      final otherPing = find.byKey(const ValueKey('home-ping-two'));
      expect(t.widget<IconButton>(otherPing).onPressed, isNotNull);
      expect(t.getSize(otherPing).shortestSide, greaterThanOrEqualTo(48));
      await tap(t, find.byKey(const ValueKey('home-refresh-two')));
      expect(client.updates, ['two']);
      expect(client.selected, 0);
      await tap(t, find.text('Развернуть все'));
      expect(find.byKey(ObjectKey(client.profiles[1])), findsOneWidget);
      expect(find.byKey(ObjectKey(client.profiles.last)), findsNothing);
      expect(client.choices, isEmpty);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('Home opens VPN settings and returns to the selected provider', (
    t,
  ) async {
    final client = _Client(first: 4);
    await mount(t, client);
    await tap(t, find.byTooltip('Открыть настройки VPN'));
    expect(
      t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      3,
    );
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(selected.hitTestable(), findsOneWidget);
    expect(client.choices, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('Selected source can be managed at 320 dp and 200 percent text', (
    t,
  ) async {
    final client = _Client(first: 1);
    await mount(t, client, size: const Size(320, 568), scale: 2);
    final control = find.byTooltip('Управление подпиской · Север');
    await t.dragUntilVisible(control, feed, const Offset(0, -180));
    await t.pumpAndSettle();
    expect(t.getSize(control).shortestSide, greaterThanOrEqualTo(48));
    await tap(t, control);
    expect(find.text('Ссылка подписки'), findsOneWidget);
    expect(find.text('Удалить подписку'), findsOneWidget);
    expect(client.choices, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'Active home keeps real controls above three alternative servers',
    (t) async {
      final client = _Client();
      client.subscriptions[0] = client.subscriptions.first.copyWith(
        replaceApproval: true,
        approvedRouting: const RouteProfile('Xray', 'rules', [
          {'type': 'geosite', 'value': 'epicgames', 'action': 'proxy'},
          {'type': 'geoip', 'value': 'ru', 'action': 'direct'},
        ]),
      );
      client.state = 'running';
      client.status = {
        'activeProfile': client.profiles.first.fingerprint,
        'uptimeSeconds': 3182,
        'traffic': {
          'source': 'tun',
          'bytes': 1558000,
          'uploadRate': 297,
          'downloadRate': 16500,
        },
      };
      await mount(t, client);
      if (Platform.isLinux) {
        await expectLater(
          surface,
          matchesGoldenFile('goldens/mobile-active-feed.png'),
        );
      }
      expect(find.text('Туннель запущен').hitTestable(), findsOneWidget);
      expect(
        t
            .widget<IconButton>(find.byKey(const ValueKey('home-ping-one')))
            .onPressed,
        isNull,
      );
      expect(
        t
            .widget<IconButton>(find.byKey(const ValueKey('home-refresh-one')))
            .onPressed,
        isNotNull,
      );
      expect(
        find.text('Доступ в интернет не проверен').hitTestable(),
        findsOneWidget,
      );
      expect(find.text('Правила подписки').hitTestable(), findsOneWidget);
      expect(find.textContaining('2 из 2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('home-manage-one')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(ObjectKey(client.profiles[3])).hitTestable(),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('Info on Home shows SNI without switching the tunnel', (t) async {
    final client = _Client(first: 4);
    final current = client.profiles.first;
    client.state = 'running';
    client.status = {'activeProfile': current.fingerprint};
    await mount(t, client);
    for (final (label, index) in [
      ('Параметры выбранного сервера', 0),
      ('Параметры сервера №3', 2),
    ]) {
      final info = find.byTooltip(label);
      expect(t.getSize(info).shortestSide, greaterThanOrEqualTo(48));
      await tap(t, info);
      expect(find.text('SNI из профиля'), findsOneWidget);
      expect(find.text('front-$index.invalid'), findsOneWidget);
      expect(find.text('Host / :authority'), findsOneWidget);
      expect(find.textContaining('11111111'), findsNothing);
      expect(find.text('Выбрать сервер'), findsNothing);
      await tap(t, find.text('Готово'));
      expect(client.activeProfile, current.fingerprint);
      expect(client.selected, 0);
      expect(client.choices, isEmpty);
      expect(t.takeException(), isNull);
    }
  });

  testWidgets('Sensitive titles are hidden before and after switching', (
    t,
  ) async {
    final client = _Client(first: 3);
    final secrets = [
      'https://feed.invalid/private-one',
      'Private key = private-two',
      '11111111-1111-4111-8111-111111111111',
    ];
    for (final (i, label) in secrets.indexed) {
      client.profiles[i] = client.profiles[i].copyWith(name: label);
    }
    await mount(t, client);
    void verifyLabels() {
      for (final label in secrets) {
        expect(find.textContaining(label), findsNothing);
        expect(
          find.bySemanticsLabel(RegExp(RegExp.escape(label))),
          findsNothing,
        );
      }
      expect(
        find.descendant(of: selected, matching: find.text('VLESS')),
        findsOneWidget,
      );
    }

    verifyLabels();
    final next = find.byKey(ObjectKey(client.profiles[1]));
    expect(
      find.descendant(of: next, matching: find.text('№2 · VLESS')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: next, matching: find.text('SNI · front-1.invalid')),
      findsOneWidget,
    );
    await tap(t, next);
    expect(client.choices, [1]);
    verifyLabels();
    expect(client.profiles.map((row) => row.name), secrets);
  });

  for (final (label, initial) in [
    ('password=private-marker', ''),
    ('Север · TCP', 'Север · TCP'),
  ]) {
    testWidgets(
      'Rename sends only a safe initial value to the keyboard (${initial.isEmpty ? "masked" : "plain"})',
      (t) async {
        final client = _Client(first: 1);
        client.profiles[0] = client.profiles.single.copyWith(name: label);
        await mount(t, client);
        await t.tap(find.byType(NavigationDestination).at(1));
        await t.pumpAndSettle();
        await tap(t, find.byTooltip('Действия с сервером'));
        await tap(t, find.text('Переименовать'));
        final input = find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(EditableText),
        );
        expect(t.widget<EditableText>(input).controller.text, initial);
        if (initial.isEmpty) {
          expect(find.textContaining('private-marker'), findsNothing);
        }
        await t.tap(find.text('Отмена'));
        await t.pumpAndSettle();
        expect(client.profiles.single.name, label);
      },
    );
  }

  testWidgets('Home returns to the power control on VPN tab retap', (t) async {
    final client = _Client();
    await mount(t, client);
    await t.drag(feed, const Offset(0, -700));
    await t.pumpAndSettle();
    expect(power.hitTestable(), findsNothing);
    await t.tap(find.byType(NavigationDestination).first);
    await t.pumpAndSettle();
    expect(power.hitTestable(), findsOneWidget);
    expect(client.choices, isEmpty);
  });
}
