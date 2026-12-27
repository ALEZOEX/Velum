import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_icons.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

class _DesktopClient extends VelumClient {
  _DesktopClient(Directory directory, DaemonRequest request)
    : super(directory: directory, daemonRequest: request);

  @override
  bool get systemProxySupported => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const power = ValueKey('arena-power');
  final calls = <String>[];
  final catalogRequests = <Map<String, dynamic>?>[];
  late Completer<Map<String, dynamic>> pending;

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

  Future<VelumClient> mount(
    WidgetTester tester, {
    Size size = const Size(800, 970),
    double scale = 1,
    bool running = true,
    bool richSubscription = false,
  }) async {
    calls.clear();
    catalogRequests.clear();
    pending = Completer();
    final directory = Directory.systemTemp.createTempSync('velum-desktop-ux-');
    addTearDown(() => directory.delete(recursive: true));
    final client =
        _DesktopClient(directory, (method, body) async {
            calls.add(method);
            if (method == 'logs') return {'entries': []};
            if (method == 'geodata') {
              catalogRequests.add(body);
              return {'entries': []};
            }
            return pending.future;
          })
          ..state = running ? 'running' : 'disconnected'
          ..mode = 'proxy'
          ..status = {
            'verified': false,
            'proxy': '127.0.0.1:2345',
            'uploadRate': 8192,
            'downloadRate': 1212416,
            'uptimeSeconds': 257,
          }
          ..systemProxyStatus = SystemProxyStatus.enabled
          ..settings['systemProxy'] = true;
    if (richSubscription) {
      client.subscriptions.add(
        Subscription(
          id: 's',
          url: 'https://example.invalid/sub',
          title: 'Проверка очень длинного названия провайдера',
          total: 1230000000000,
          download: 1100000000000,
          lastUpdated: DateTime.utc(2025, 1, 1),
          expires: DateTime.utc(2090, 1, 1),
          supportUrl: 'https://example.invalid/help',
          webpageUrl: 'https://example.invalid',
        ),
      );
    }
    for (final (index, name) in ['Alpha', 'Beta', 'Gamma'].indexed) {
      client.profiles.add(
        Profile(
          'hy2://fake@192.0.2.${index + 1}:443',
          name,
          id: name,
          latencyMs: richSubscription ? 12000 : null,
          subscriptionId: richSubscription ? 's' : null,
        ),
      );
    }
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(client.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('desktop-view'),
        child: VelumApp(client: client, initialize: false),
      ),
    );
    await tester.pumpAndSettle();
    return client;
  }

  Future<void> go(WidgetTester tester, int index) async {
    await tester.tap(
      find.byKey(ValueKey('nav-$index')),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('partial usage only shows the known limit', (tester) async {
    final client = await mount(tester, richSubscription: true);
    client.subscriptions[0] = client.subscriptions.single.copyWith(
      download: 1 << 30,
      total: 2 << 30,
    );
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Лимит · 2.0 ГБ'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await go(tester, 1);
    expect(find.text('Лимит · 2 ГБ'), findsOneWidget);
    expect(find.text('50%'), findsNothing);
    await tester.tap(find.byTooltip('Настройки подписок'));
    await tester.pumpAndSettle();
    expect(find.text('Лимит · 2.0 ГБ'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    client.subscriptions[0] = client.subscriptions.single.copyWith(upload: 0);
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('1.0 ГБ из 2.0 ГБ'), findsOneWidget);
    await go(tester, 1);
    expect(find.text('1 ГБ / 2 ГБ'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    await go(tester, 0);
    expect(find.text('1.0 ГБ / 2.0 ГБ'), findsOneWidget);
    final progress = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(progress.value, 0.5);
  });

  testWidgets('unverified proxy in the compact desktop layout', (tester) async {
    await mount(tester, size: const Size(480, 900));
    // The fixture only has Hysteria2 servers. A lit TCP probe would
    // suggest a check that cannot measure any of those servers.
    expect(find.byTooltip('Нет серверов для проверки TCP'), findsOneWidget);
    await expectLater(
      find.byKey(const ValueKey('desktop-view')),
      matchesGoldenFile('goldens/desktop-running-unverified.png'),
    );
  }, skip: !Platform.isLinux);

  testWidgets(
    'running proxy without verification makes no connectivity claims',
    (tester) async {
      final client = await mount(tester);
      final falseClaim = find.textContaining(
        RegExp('Подключено|VPN подключен|соединение: установлено'),
      );
      expect(falseClaim, findsNothing);
      expect(find.textContaining('Ядро запущено'), findsWidgets);
      await go(tester, 5);
      expect(falseClaim, findsNothing);
      expect(find.textContaining('127.0.0.1:2345'), findsWidgets);
      client.status['verified'] = true;
      client.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('Соединение проверено'), findsWidgets);
    },
  );

  const checked = {
    'state': 'running',
    'mode': 'proxy',
    'verified': true,
    'latencyMs': 37,
    'connectedAt': '2026-03-01T10:00:00Z',
  };

  testWidgets('only a manual HTTPS check starts a minute of verification', (
    tester,
  ) async {
    final client = await mount(tester);
    final check = find.text('Проверить');
    final success = find.text('Соединение проверено');
    // A previous GUI may have checked this still-running service hours ago.
    pending.complete(checked);
    await client.refresh();
    await tester.pump();
    expect(success, findsNothing);
    expect(client.latencyMs, isNull);

    await tester.tap(check);
    await tester.pump();
    expect(success, findsOneWidget);
    expect(find.text('37 мс'), findsOneWidget);
    await tester.pump(const Duration(seconds: 59));
    await client.refresh();
    await tester.pump();
    expect(success, findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(success, findsNothing);
    expect(find.text('37 мс'), findsNothing);
    expect(find.text('Ядро запущено'), findsWidgets);
    await client.refresh();
    await tester.pump();
    expect(client.verified, isFalse);
    expect(calls, ['status', 'check', 'status', 'status']);

    await tester.tap(check);
    await tester.pump();
    expect(success, findsOneWidget);
    pending = Completer();
    await tester.tap(check);
    await tester.pump();
    expect(success, findsNothing);
    expect(find.text('37 мс'), findsNothing);
    pending.completeError(const FormatException('Проверка HTTPS не прошла'));
    await tester.pumpAndSettle();
    expect(find.text('Проверка HTTPS не прошла'), findsWidgets);
    expect(client.verified, isFalse);
    expect(client.latencyMs, isNull);
  });

  testWidgets('a stale poll cannot revoke a later check or revive a session', (
    tester,
  ) async {
    final client = await mount(tester);
    final earlier = pending;
    final poll = client.refresh();
    pending = Completer()..complete(checked);
    await client.checkConnection();
    earlier.complete({'state': 'error'});
    await poll;
    expect(client.verified, isTrue);
    pending = Completer()
      ..complete({...checked, 'connectedAt': '2026-03-01T10:01:00Z'});
    await client.refresh();
    expect(client.verified, isFalse);
    expect(client.latencyMs, isNull);
    await client.checkConnection();
    expect(client.verified, isTrue);
    pending = Completer();
    final lost = client.refresh();
    pending.completeError(const SocketException('offline'));
    await lost;
    expect(client.state, 'offline');
    expect(client.verified, isFalse);
    expect(client.latencyMs, isNull);
  });

  testWidgets('double click before the next frame cannot undo a connection', (
    tester,
  ) async {
    final client = await mount(tester, running: false);
    await tester.tap(find.byKey(power), kind: PointerDeviceKind.mouse);
    await tester.tap(find.byKey(power), kind: PointerDeviceKind.mouse);
    pending.complete({'state': 'running', 'mode': 'proxy'});
    await tester.pumpAndSettle();
    expect(calls, ['connect']);
    expect(client.running, isTrue);
  });

  testWidgets('power retries after a rejected connection', (tester) async {
    final client = await mount(tester, running: false);
    await tester.tap(find.byKey(power));
    pending.completeError(const FormatException('Ошибка подключения.'));
    await tester.pumpAndSettle();
    expect(client.running, isFalse);
    expect(find.text('Ошибка подключения.'), findsOneWidget);
    pending = Completer();
    await tester.tap(find.byKey(power));
    pending.complete({'state': 'running', 'mode': 'proxy'});
    await tester.pumpAndSettle();
    expect(calls, ['connect', 'connect']);
    expect(client.running, isTrue);
  });

  testWidgets('Tab and Space navigate to the server list', (tester) async {
    await mount(tester);
    final label = find.descendant(
      of: find.byKey(const ValueKey('nav-1')),
      matching: find.text('Серверы'),
    );
    for (var i = 0; i < 36 && !Focus.of(tester.element(label)).hasFocus; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(Focus.of(tester.element(label)).hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Добавить провайдера или сервер'), findsOneWidget);
    expect(calls, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets(
    'subscription refresh does not relabel an active tunnel or lock its replacement',
    (tester) async {
      final client = await mount(
        tester,
        size: const Size(800, 1150),
        richSubscription: true,
      );
      // The subscription no longer lists Alpha. Its session is still running.
      final active = client.profiles.removeAt(0).fingerprint;
      client.status['activeProfile'] = active;
      client.notifyListeners();
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.text('Beta'), findsOneWidget);
      expect(find.text('Активен другой профиль'), findsOneWidget);

      for (final page in [0, 1]) {
        if (page == 1) await go(tester, page);
        pending = Completer();
        await tester.tap(find.text('Beta'));
        await tester.pump();
        expect(calls, List.filled(page + 1, 'connect'));
        pending.completeError(const FormatException('Профиль недоступен.'));
        await tester.pumpAndSettle();
        expect(client.activeProfile, active);
        expect(client.running, isTrue);
      }
    },
  );

  testWidgets(
    'rapid mouse switches keep one request, selected profile and a visible error',
    (tester) async {
      final client = await mount(tester);
      await go(tester, 1);
      for (final name in ['Beta', 'Gamma']) {
        await tester.tap(find.text(name), kind: PointerDeviceKind.mouse);
        await tester.pump();
      }
      expect(calls, ['connect']);
      pending.completeError(const FormatException('Профиль недоступен.'));
      await tester.pumpAndSettle();
      expect(client.selected, 0);
      expect(find.text('Профиль недоступен.'), findsOneWidget);
    },
  );

  testWidgets(
    'power button works with Tab and Enter and ignores another tap while busy',
    (tester) async {
      final client = await mount(tester, running: false);
      final icon = find.descendant(
        of: find.byKey(power),
        matching: find.byType(ArenaGlyph),
      );
      for (var i = 0; i < 16 && !Focus.of(tester.element(icon)).hasFocus; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(Focus.of(tester.element(icon)).hasFocus, isTrue);
      expect(tester.getSemantics(find.byKey(power)).label, 'Подключить');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.tap(find.byKey(power), kind: PointerDeviceKind.mouse);
      await tester.pump();
      pending.complete({
        'state': 'running',
        'mode': 'proxy',
        'verified': false,
      });
      await tester.pumpAndSettle();
      expect(client.running, isTrue);
      expect(calls, ['connect']);
      expect(tester.getSemantics(find.byKey(power)).label, 'Отключить');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  for (final (width, scale) in [
    (440.0, 1.0),
    (440.0, 1.3),
    (360.0, 1.3),
    (760.0, 1.3),
  ]) {
    testWidgets(
      'desktop window at $width×640 fits tabs and dialogs at ${scale}x',
      (tester) async {
        await mount(
          tester,
          size: Size(width, 640),
          scale: scale,
          richSubscription: true,
        );
        for (final index in [0, 1, 3, 5, 4]) {
          await go(tester, index);
          if (index == 4) {
            await tester.tap(find.byTooltip('Закрыть журнал'));
            await tester.pumpAndSettle();
            continue;
          }
          await tester.drag(
            find.byType(Scrollable).first,
            const Offset(0, -1800),
          );
          await tester.pumpAndSettle();
        }
        await go(tester, 1);
        await tester.tap(find.byTooltip('Добавить провайдера или сервер'));
        await tester.pumpAndSettle();
        expect(find.text('Ссылка'), findsOneWidget);
        await tester.tap(find.byTooltip('Закрыть импорт'));
        await tester.pumpAndSettle();
        expect(calls, ['geodata', 'logs']);
        expect(catalogRequests, [
          null,
        ], reason: 'Opening routing only lists installed datasets.');
        expect(tester.takeException(), isNull);
      },
    );
  }
}
