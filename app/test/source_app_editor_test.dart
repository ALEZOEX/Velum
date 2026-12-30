import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/desktop_source_apps.dart';
import 'package:velum/mobile_subscription_routing.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

const _source = Subscription(
  id: 'a',
  title: 'Source A',
  url: 'https://provider.invalid/secret',
  approvedRouting: RouteProfile('Xray', 'rules', [
    {'type': 'domain', 'value': 'example.invalid', 'action': 'proxy'},
    {'type': 'domain', 'value': 'blocked.invalid', 'action': 'block'},
    {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
  ]),
);

class _Client extends VelumClient {
  _Client() {
    subscriptions.add(_source);
    profiles.add(
      const Profile(
        'socks5://example.invalid:443',
        'Server',
        id: '1',
        subscriptionId: 'a',
      ),
    );
    state = 'disconnected';
    settings['mode'] = 'tun';
    status = {
      'profileSourceSupported': true,
      'windowsTunOwnerVersion': 2,
      'activeRuleDigest': '',
      'connectionPending': false,
    };
  }

  final writes = <SourceAppPolicy>[];
  bool guard = false;
  bool fail = false;

  @override
  bool get supportsProcessRouteGuard => guard;
  @override
  bool get usesWindowsService => windows;
  bool windows = true;

  @override
  Future<void> setSourceApps(Subscription source, SourceAppPolicy apps) async {
    expect(source, same(subscriptions.single));
    if (fail) throw StateError('failed');
    writes.add(apps);
  }

  void update() => notifyListeners();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

final _tile = find.text('Приложения для этой подписки');
final _save = find.widgetWithText(FilledButton, 'Сохранить');

Future<_Client> _open(
  WidgetTester tester, {
  Subscription source = _source,
}) async {
  final client = _Client();
  client.subscriptions[0] = source;
  addTearDown(client.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: DesktopSourceApps(
          client: client,
          source: source,
          chooseFile: ({required bool windows}) async => r'C:\Apps\Client.exe',
        ),
      ),
    ),
  );
  await _tap(tester, _tile);
  return client;
}

void main() {
  testWidgets(
    'a shadowed exception is visible before consent and clears on removal',
    (tester) async {
      final client = await _open(
        tester,
        source: _source.copyWith(
          replaceApproval: true,
          approvedRouting: const RouteProfile('Game', 'rules', [
            {'type': 'protocol', 'value': 'tcp', 'action': 'proxy'},
            {'type': 'protocol', 'value': 'udp', 'action': 'block'},
          ]),
        ),
      );
      await _tap(tester, find.text('Напрямую'));
      final warning = find.textContaining('Исключение не изменит маршрут');
      expect(warning, findsNothing);
      await _tap(tester, find.text('Выбрать файл'));
      expect(warning, findsOneWidget);
      final consent = find.byType(Checkbox);
      expect(
        tester.getBottomLeft(warning).dy,
        lessThan(tester.getTopLeft(consent).dy),
      );
      expect(tester.widget<FilledButton>(_save).onPressed, isNull);
      await _tap(tester, find.byTooltip('Убрать из списка'));
      expect(warning, findsNothing);
      expect(client.writes, isEmpty);
    },
  );

  testWidgets('UDP reuse warning is accessible in both local modes', (
    tester,
  ) async {
    final client = await _open(tester);
    client.guard = true;
    client.update();
    await tester.pumpAndSettle();
    final warning = find.textContaining('до конца UDP-сессии');
    expect(warning, findsNothing);
    for (final mode in ['Напрямую', 'Выбранные']) {
      await _tap(tester, find.text(mode));
      await tester.ensureVisible(warning);
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel(
          RegExp('тот же локальный IP и порт.*прежним маршрутом.*в обход VPN'),
        ),
        findsOneWidget,
      );
    }
    await _tap(tester, find.text('Обход'));
    expect(warning, findsNothing);
  });

  testWidgets('Windows requires owner support even with a guard', (
    tester,
  ) async {
    final client = await _open(tester);
    client.guard = true;
    client.status.remove('windowsTunOwnerVersion');
    client.status['linuxTunUdpLeaseVersion'] = 2;
    client.update();
    await tester.pumpAndSettle();
    expect(find.text(VelumClient.windowsTunOwnerNotice), findsOneWidget);
    for (final mode in ['Напрямую', 'Выбранные']) {
      final chip = find.widgetWithText(ChoiceChip, mode);
      expect(tester.widget<ChoiceChip>(chip).onSelected, isNull);
    }
  });

  if (Platform.isLinux) {
    testWidgets(
      'Linux requires UDP protection for local choices and warns about shared sockets',
      (tester) async {
        final client = await _open(tester);
        client.windows = false;
        client.guard = true;
        client.update();
        await tester.pumpAndSettle();
        expect(find.text(VelumClient.linuxTunUdpLeaseNotice), findsOneWidget);
        for (final mode in ['Напрямую', 'Выбранные']) {
          final chip = find.widgetWithText(ChoiceChip, mode);
          expect(tester.widget<ChoiceChip>(chip).onSelected, isNull);
        }
        client.status['linuxTunUdpLeaseVersion'] = 2;
        client.update();
        await tester.pumpAndSettle();
        for (final mode in ['Напрямую', 'Выбранные']) {
          await _tap(tester, find.text(mode));
          final warning = find.textContaining('общий UDP-сокет');
          await tester.ensureVisible(warning);
          await tester.pumpAndSettle();
          expect(
            find.bySemanticsLabel(
              RegExp('общий UDP-сокет.*одновременно.*в обход VPN.*kill switch'),
            ),
            findsOneWidget,
          );
          expect(find.textContaining('до конца UDP-сессии'), findsNothing);
        }
      },
    );
  }

  testWidgets('restoring the approved policy clears the local list', (
    tester,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    final source = _source.copyWith(
      sourceApps: SourceAppPolicy(SourceAppMode.direct, [
        'Client.exe',
      ], windows: true),
    );
    client.subscriptions[0] = source;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DesktopSourceApps(client: client, source: source),
        ),
      ),
    );
    await _tap(tester, _tile);
    expect(tester.widget<FilledButton>(_save).onPressed, isNull);
    client.status.remove('windowsTunOwnerVersion');
    client.update();
    await tester.pumpAndSettle();
    expect(find.text(VelumClient.windowsTunOwnerNotice), findsOneWidget);
    await _tap(tester, find.text('Обход'));
    await _tap(tester, _save);
    expect(client.writes.single.mode, SourceAppMode.provider);
    expect(client.writes.single.processes, isEmpty);
    expect(source.approvedRouting, same(_source.approvedRouting));
  });

  testWidgets('explicit consent applies to one attempt and one list', (
    tester,
  ) async {
    final client = await _open(tester);
    await _tap(tester, find.text('Напрямую'));
    expect(find.textContaining('№ 2'), findsOneWidget);
    expect(find.textContaining('для локального прокси Velum'), findsOneWidget);
    expect(find.textContaining('системным DNS'), findsOneWidget);
    expect(find.textContaining('с точностью до регистра'), findsOneWidget);
    await _tap(tester, find.text('Выбрать файл'));
    expect(find.text('Client.exe'), findsOneWidget);
    expect(tester.widget<FilledButton>(_save).onPressed, isNull);
    await _tap(tester, find.byType(Checkbox));
    await _tap(tester, find.byTooltip('Убрать из списка'));
    await _tap(tester, find.text('Выбрать файл'));
    expect(tester.widget<FilledButton>(_save).onPressed, isNull);
    await _tap(tester, find.byType(Checkbox));
    client.fail = true;
    await _tap(tester, _save);
    expect(tester.widget<FilledButton>(_save).onPressed, isNull);
    client.fail = false;
    await _tap(tester, find.byType(Checkbox));
    expect(client.writes, isEmpty);
    await _tap(tester, _save);
    expect(client.writes.single.mode, SourceAppMode.direct);
    expect(client.writes.single.processes, ['Client.exe']);
    expect(client.state, 'disconnected');
  });

  testWidgets(
    'selected mode tracks service capability and pending connections',
    (tester) async {
      final client = await _open(tester);
      final only = find.widgetWithText(ChoiceChip, 'Выбранные');
      expect(tester.widget<ChoiceChip>(only).onSelected, isNull);
      client.guard = true;
      client.update();
      await tester.pumpAndSettle();
      await _tap(tester, only);
      expect(find.textContaining('особенно для UDP'), findsOneWidget);
      expect(find.textContaining('действует только в TUN'), findsOneWidget);
      expect(
        find.textContaining(
          'Через локальный прокси такой трафик может выйти напрямую',
        ),
        findsOneWidget,
      );
      await _tap(tester, find.text('Выбрать файл'));
      await _tap(tester, find.byType(Checkbox));
      expect(tester.widget<FilledButton>(_save).onPressed, isNotNull);
      client.guard = false;
      client.update();
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(_save).onPressed, isNull);
      client.guard = true;
      client.status['connectionPending'] = true;
      client.update();
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(_save).onPressed, isNull);
      client.status['connectionPending'] = false;
      client.subscriptions.clear();
      client.update();
      await tester.pumpAndSettle();
      expect(find.textContaining('Подписка изменилась'), findsOneWidget);
      expect(tester.widget<FilledButton>(_save).onPressed, isNull);
      expect(client.writes, isEmpty);
    },
  );

  testWidgets(
    'routing and subscription show the same editor for approved rules',
    (tester) async {
      final client = _Client();
      addTearDown(client.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArenaRouting(client: client, onBack: () {}),
          ),
        ),
      );
      await _tap(tester, _tile);
      await _tap(tester, find.text('Отмена'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SubscriptionRoutingTile(client: client, source: _source),
          ),
        ),
      );
      await _tap(tester, find.text('Правила подписки'));
      await _tap(tester, _tile);
      await _tap(tester, find.text('Отмена'));
      client.settings['mode'] = 'proxy';
      client.update();
      await tester.pumpAndSettle();
      final tile = find.ancestor(of: _tile, matching: find.byType(ListTile));
      expect(tester.widget<ListTile>(tile).onTap, isNull);
      expect(find.textContaining('secret'), findsNothing);
      expect(client.writes, isEmpty);
    },
  );
}
