import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_subscription_routing.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/route_rules.dart';

const _fallback = [
  {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  {'type': 'protocol', 'value': 'udp', 'action': 'proxy'},
];
const _rules = RouteProfile('Xray', 'rules', [
  {'type': 'geosite', 'value': 'ru', 'action': 'direct'},
  {'type': 'domain', 'value': 'example.invalid', 'action': 'block'},
  {'type': 'geoip', 'value': 'ru', 'action': 'proxy'},
  {'type': 'geosite', 'value': 'ru', 'action': 'proxy'},
  ..._fallback,
]);
const _old = RouteProfile('Xray', 'rules', [
  {'type': 'geoip', 'value': 'de', 'action': 'direct'},
  ..._fallback,
]);

class _Client extends VelumClient {
  _Client(Subscription source)
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected request'),
      ) {
    subscriptions.add(source);
    state = 'disconnected';
  }

  _Client.desktop(Subscription source) : super(directory: Directory('unused')) {
    subscriptions.add(source);
    state = 'error';
    status = {
      'profileSourceSupported': true,
      'activeRuleDigest': '',
      'connectionPending': false,
    };
  }

  @override
  final RouteCatalog routeCatalog = {
    'geosite': {'ru'},
  };
  final choices = <bool>[];
  bool failSave = false;
  bool loading = false;
  int retries = 0;
  void emitChange() => notifyListeners();

  @override
  bool preparingSubscriptionGeo(String id) => loading;
  @override
  String subscriptionGeoError(String id) => 'Геобаза недоступна';
  @override
  Future<void> prepareSubscriptionGeo(Subscription source) async {
    retries++;
    routeCatalog['geoip'] = {'ru'};
    emitChange();
  }

  @override
  Future<void> setSubscriptionRouting(
    Subscription source, {
    required bool enabled,
  }) async {
    choices.add(enabled);
    if (failSave) throw StateError(source.url);
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<_Client> _open(
  WidgetTester tester, {
  RouteProfile? suggested = _rules,
  RouteProfile? approved,
  bool unsupported = false,
  double scale = 1,
  bool desktop = false,
}) async {
  final source = Subscription(
    id: 'one',
    title: 'token=secret',
    url: 'https://example.invalid/secret',
    suggestedRouting: suggested,
    approvedRouting: approved,
    unsupportedRouting: unsupported,
  );
  final client = desktop ? _Client.desktop(source) : _Client(source);
  addTearDown(client.dispose);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: Scaffold(
        body: SingleChildScrollView(
          child: SubscriptionRoutingTile(client: client, source: source),
        ),
      ),
    ),
  );
  await _tap(tester, 'Правила подписки');
  return client;
}

void main() {
  for (final desktop in [false, true]) {
    for (final saved in [false, true]) {
      testWidgets(
        'skipped header is visible without offering its rules (desktop $desktop saved $saved)',
        (tester) async {
          const notice = 'В полном списке нет правил короткой выдачи.';
          final source = Subscription(
            id: 'one',
            title: 'legitimate',
            url: 'https://example.invalid/secret',
            routingNotice: notice,
            approvedRouting: saved
                ? const RouteProfile('Xray', 'rules', _fallback)
                : null,
          );
          final client = desktop ? _Client.desktop(source) : _Client(source);
          addTearDown(client.dispose);
          await tester.binding.setSurfaceSize(const Size(320, 480));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: SubscriptionRoutingTile(
                    client: client,
                    source: source,
                    compact: true,
                  ),
                ),
              ),
            ),
          );
          expect(find.textContaining(notice), findsOneWidget);
          expect(find.text('Принять правила'), findsNothing);
          expect(find.textContaining('secret'), findsNothing);
          if (saved) {
            await _tap(tester, 'Правила подписки');
            expect(
              find.text('В последнем обновлении нет правил.'),
              findsOneWidget,
            );
            expect(find.text('Принять новую версию'), findsNothing);
          } else {
            expect(find.text('Правила подписки'), findsNothing);
          }
          expect(client.choices, isEmpty);
          expect(client.retries, 0);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'general profile and proposal have separate Geo counts on a narrow tile',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 480));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final client = await _open(tester, scale: 2);
      expect(find.text('Выбран общий профиль'), findsOneWidget);
      expect(find.text('Геобазы не нужны'), findsOneWidget);
      client.settings.addAll({'routeMode': 'rules', 'rules': _old.rules});
      client.emitChange();
      await tester.pumpAndSettle();
      expect(find.text('Геобаз готово · 0 из 1'), findsOneWidget);
      expect(find.text('Геобаз готово · 1 из 2'), findsOneWidget);
      await _tap(tester, 'Закрыть');
      expect(
        find.textContaining('Выбран общий профиль\nГеобаз готово · 0 из 1'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Предложение провайдера\nГеобаз готово · 1 из 2'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop proxy only permits changes while idle and disconnected',
    (tester) async {
      final client = await _open(tester, desktop: true, approved: _old);
      expect(find.textContaining('Через локальный прокси'), findsOneWidget);
      expect(find.textContaining('Системные исключения'), findsOneWidget);
      expect(find.textContaining('Android'), findsNothing);
      await _tap(tester, 'Повторить загрузку');
      for (final (state, busy) in [
        ('error', false),
        ('running', false),
        ('disconnected', true),
      ]) {
        client.state = state;
        client.busy = busy;
        client.emitChange();
        await tester.pumpAndSettle();
        await _tap(tester, 'Принять новую версию');
        await _tap(tester, 'Вернуть общий профиль');
        expect(client.choices, isEmpty);
      }
      client.busy = false;
      client.settings['mode'] = 'tun';
      client.emitChange();
      await tester.pumpAndSettle();
      expect(find.textContaining('Через локальный прокси'), findsNothing);
      await _tap(tester, 'Принять новую версию');
      expect(client.choices, [true]);
    },
  );

  testWidgets(
    'Geo progress counts unique typed IDs and retry never implies consent',
    (tester) async {
      final client = await _open(tester);
      expect(find.text('Геобаз готово · 1 из 2'), findsOneWidget);
      expect(find.textContaining('DNS провайдера'), findsOneWidget);
      expect(find.textContaining('в обход VPN'), findsOneWidget);
      await _tap(tester, 'Принять правила');
      client.loading = true;
      client.emitChange();
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('Повторить загрузку'), findsNothing);
      client.loading = false;
      client.state = 'running';
      client.emitChange();
      await tester.pumpAndSettle();
      await _tap(tester, 'Повторить загрузку');
      expect(client.retries, 1);
      expect(find.text('Геобаз готово · 2 из 2'), findsOneWidget);
      await _tap(tester, 'Принять правила');
      expect(client.choices, isEmpty);
      client.state = 'disconnected';
      client.emitChange();
      await tester.pumpAndSettle();
      expect(client.choices, isEmpty);
      await _tap(tester, 'Принять правила');
      expect(client.choices, [true]);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets(
    'small screen shows ordered details and invalidates a stale review',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 480));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final client = await _open(tester, scale: 2);
      await _tap(tester, 'Все правила · 6');
      expect(find.text('1. GeoSite · Напрямую'), findsOneWidget);
      final list = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      );
      for (final label in [
        'example.invalid',
        '3. GeoIP · Через прокси',
        '4. GeoSite · Через прокси',
        '6. Протокол · Через прокси',
      ]) {
        await tester.scrollUntilVisible(
          find.text(label),
          120,
          scrollable: list,
        );
        expect(find.text(label), findsOneWidget);
      }
      client.subscriptions[0] = client.subscriptions.single.copyWith(
        title: 'Changed',
      );
      client.emitChange();
      await tester.pumpAndSettle();
      expect(find.text('6. Протокол · Через прокси'), findsNothing);
      await _tap(tester, 'Назад');
      expect(find.textContaining('Подписка изменилась'), findsOneWidget);
      expect(find.text('Принять правила'), findsNothing);
      expect(client.choices, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'new version only requires its own bases, safe failure retains choice',
    (tester) async {
      final client = await _open(tester, approved: _old);
      expect(find.text('Принятая версия'), findsOneWidget);
      await _tap(tester, 'Повторить загрузку');
      expect(find.text('Выбрана одобренная вами версия'), findsOneWidget);
      expect(find.text('Геобаз готово · 0 из 1'), findsOneWidget);
      expect(find.text('Геобаз готово · 2 из 2'), findsOneWidget);
      expect(find.textContaining('2 из 3'), findsNothing);
      client.failSave = true;
      await _tap(tester, 'Принять новую версию');
      expect(find.textContaining('Не удалось сохранить'), findsOneWidget);
      expect(find.textContaining('secret', skipOffstage: false), findsNothing);
      expect(client.choices, [true]);
      client.failSave = false;
      await _tap(tester, 'Вернуть общий профиль');
      expect(client.choices, [true, false]);
    },
  );

  testWidgets(
    'unsupported update keeps the approved version removable despite Geo failure',
    (tester) async {
      final client = await _open(
        tester,
        approved: _old,
        suggested: null,
        unsupported: true,
      );
      expect(find.textContaining('Применить их нельзя'), findsOneWidget);
      expect(find.text('Геобаза недоступна'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
      await _tap(tester, 'Вернуть общий профиль');
      expect(client.choices, [false]);
    },
  );

  testWidgets('equal rules in fresh maps require no new consent', (
    tester,
  ) async {
    final copy = _rules.copyWith(
      rules: [
        for (final row in _rules.rules) {...row},
      ],
    );
    final client = await _open(tester, approved: copy);
    expect(find.text('Все правила · 6'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    await _tap(tester, 'Закрыть');
    expect(client.choices, isEmpty);
  });
}
