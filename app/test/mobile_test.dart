import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

class _SubscriptionHttp extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _SubscriptionHttp(this.body);
  final String body;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _Request(body);
  @override
  void close({bool force = false}) {}
}

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  String? value(String name) => null;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.body);
  final String body;
  @override
  bool followRedirects = true;
  @override
  final headers = _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(body);
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.body);
  final String body;
  @override
  int get statusCode => 200;
  @override
  final headers = _Headers();
  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>> sink)? onTimeout,
  }) => Stream.value(utf8.encode(body));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late VelumClient client;
  final calls = <String>[];
  late Completer<Map<String, dynamic>> connected;
  String? requestedUri;
  late Map<String, dynamic> status;
  const power = ValueKey('arena-power');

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

  void prepare() {
    directory = Directory.systemTemp.createTempSync('velum-mobile-');
    calls.clear();
    connected = Completer();
    requestedUri = null;
    status = {'state': 'disconnected'};
    client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        calls.add(method);
        if (method == 'status') return status;
        if (method == 'connect') {
          requestedUri = body?['uri'] as String?;
          return connected.future;
        }
        if (method == 'logs') {
          return {
            'entries': [
              {'level': 'INFO', 'message': 'Example'},
            ],
          };
        }
        return {'state': 'disconnected'};
      },
    )..state = 'disconnected';
    client.profiles.add(parseProfile('trojan://fake@192.0.2.1:443#Хельсинки'));
    addTearDown(() async {
      client.dispose();
      await directory.delete(recursive: true);
    });
  }

  Future<void> mount(WidgetTester tester, Size size, {double scale = 1}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('mobile-view'),
        child: MobileApp(client: client),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tab(WidgetTester tester, int index) async {
    await tester.tap(find.byType(NavigationDestination).at(index));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'double tap while awaiting Android consent sends only one command',
    (tester) async {
      prepare();
      await mount(tester, const Size(360, 800));
      await tester.tap(find.byKey(power));
      await tester.pump();
      await tester.tap(find.byKey(power));
      await tester.pump();
      expect(calls, ['connect']);
      connected.complete({
        'state': 'running',
        'mode': 'tun',
        'verified': false,
      });
      await tester.pumpAndSettle();
      expect(calls, ['connect']);
      expect(find.text('Туннель запущен'), findsOneWidget);
      expect(find.text('Доступ в интернет не проверен'), findsOneWidget);
      expect(find.text('Соединение проверено'), findsNothing);
      await tester.tap(find.byKey(power));
      await tester.pumpAndSettle();
      expect(calls, ['connect', 'disconnect']);
      expect(find.text('VPN выключен'), findsOneWidget);
    },
  );

  for (final state in ['connecting', 'reconnecting']) {
    testWidgets('Android $state can be stopped once without a profile', (
      tester,
    ) async {
      prepare();
      client.profiles.clear();
      client
        ..state = state
        ..status = {'verified': true, 'uptimeSeconds': 10}
        ..message = 'Нет доступной сети.';
      await mount(tester, const Size(320, 568), scale: 1.3);
      expect(find.text('Нет доступной сети.'), findsOneWidget);
      expect(find.text('00:00:10'), findsNothing);
      expect(find.text('Туннель запущен'), findsNothing);
      expect(find.text('Соединение проверено'), findsNothing);
      expect(
        find.text(
          state == 'connecting' ? 'Подключение…' : 'Повторное подключение…',
        ),
        findsOneWidget,
      );
      final button = find.byKey(power);
      expect(tester.getSemantics(button).label, 'Отключить VPN');
      expect(tester.getSize(button).shortestSide, greaterThanOrEqualTo(48));
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      await tester.tap(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(calls, ['disconnect']);
      expect(find.text('Добавьте сервер'), findsOneWidget);
    });
  }

  testWidgets('session traffic labels distinguish VPN from app counters', (
    tester,
  ) async {
    prepare();
    await mount(tester, const Size(320, 568), scale: 1.75);
    Future<void> poll(Object? traffic, {String state = 'running'}) async {
      status = {
        'state': state,
        'uptimeSeconds': 10,
        'verified': false,
        'traffic': traffic,
      };
      await client.refresh();
      await tester.pumpAndSettle();
    }

    await poll({'source': 'tun', 'bytes': 2048});
    expect(find.text('Трафик VPN-интерфейса за сеанс · 2 КБ'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsNothing);
    expect(find.text('Доступ в интернет не проверен'), findsOneWidget);
    const app = {'source': 'uid', 'bytes': 1048576};
    await poll(app);
    expect(find.textContaining('Трафик VPN'), findsNothing);
    expect(find.text('Трафик Velum (UID) за сеанс · 1.0 МБ'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsOneWidget);
    expect(find.textContaining('↑'), findsNothing);
    expect(find.textContaining('↓'), findsNothing);
    expect(tester.takeException(), isNull);
    await poll(app, state: 'reconnecting');
    expect(find.textContaining('за сеанс'), findsNothing);

    for (final invalid in [
      null,
      {'source': 'tun', 'bytes': -1},
      {'source': 'uid', 'bytes': 0},
      {'source': 'tun', 'bytes': '256'},
      {'source': 'device', 'bytes': 4096},
      {'bytes': 10},
    ]) {
      await poll(invalid);
      expect(find.textContaining('за сеанс'), findsNothing);
      expect(find.text('Туннель запущен'), findsOneWidget);
    }
  });

  testWidgets('loss of status hides stale traffic and only retries status', (
    tester,
  ) async {
    prepare();
    client
      ..state = 'offline'
      ..status = {'verified': true, 'uptimeSeconds': 10};
    status = {'state': 'reconnecting', 'error': 'Нет доступной сети.'};
    await mount(tester, const Size(360, 800));
    expect(find.text('Статус VPN неизвестен'), findsOneWidget);
    expect(find.text('00:00:10'), findsNothing);
    expect(find.text('Соединение проверено'), findsNothing);
    await tester.tap(find.byKey(power));
    await tester.pumpAndSettle();
    expect(calls, ['status']);
    expect(find.text('Повторное подключение…'), findsOneWidget);
    expect(find.text('Нет доступной сети.'), findsOneWidget);
    await tab(tester, 1);
    expect(tester.widget<ListTile>(find.byType(ListTile)).enabled, isFalse);
    await tab(tester, 0);
    await tester.tap(find.byKey(power));
    await tester.tap(find.byKey(power));
    await tester.pumpAndSettle();
    expect(calls, ['status', 'disconnect']);
    expect(find.text('VPN выключен'), findsOneWidget);
  });

  void addSubscriptions() {
    client.subscriptions.addAll(const [
      Subscription(id: 'a', title: 'Север', url: 'https://example.invalid/a'),
      Subscription(id: 'b', title: 'Юг', url: 'https://example.invalid/b'),
    ]);
    client.profiles.addAll([
      parseProfile(
        'socks5://192.0.2.2:1080#Берлин',
        subscriptionId: 'a',
      ).copyWith(favorite: true),
      parseProfile(
        'trojan://fake@192.0.2.3:443#Амстердам',
        subscriptionId: 'a',
      ),
      parseProfile(
        'trojan://fake@192.0.2.4:443#Бонн',
        subscriptionId: 'b',
      ).copyWith(favorite: true),
    ]);
  }

  Future<void> filterBy(WidgetTester tester, String title) async {
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(title).last);
    await tester.pumpAndSettle();
  }

  Future<void> sortBy(WidgetTester tester, String order) async {
    await tester.tap(find.byTooltip('Сортировка'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<String>, order));
    await tester.pumpAndSettle();
  }

  testWidgets('subscription, order, search and favorites compose locally', (
    tester,
  ) async {
    prepare();
    addSubscriptions();
    final original = client.profiles.toList();
    await mount(tester, const Size(390, 844));
    await tab(tester, 1);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await filterBy(tester, 'Север');
    List<String?> names() =>
        tester.widgetList<ListTile>(find.byType(ListTile)).map((tile) {
          final star = find.descendant(
            of: find.byWidget(tile),
            matching: find.byIcon(Icons.star),
          );
          final name = (tile.title! as Text).data;
          return star.evaluate().isEmpty ? name : '★ $name';
        }).toList();
    expect(names(), ['Амстердам', '★ Берлин']);
    await sortBy(tester, 'Исходный порядок');
    expect(names(), ['★ Берлин', 'Амстердам']);
    await sortBy(tester, 'По имени');
    expect(names(), ['Амстердам', '★ Берлин']);
    await sortBy(tester, 'По протоколу');
    expect(names(), ['★ Берлин', 'Амстердам']);
    await tester.tap(find.byTooltip('Только избранные'));
    await tester.pumpAndSettle();
    expect(names(), ['★ Берлин']);
    await tester.enterText(find.byType(TextField), 'Бонн');
    await tester.pumpAndSettle();
    expect(find.text('Ничего не найдено'), findsOneWidget);
    await filterBy(tester, 'Юг');
    expect(names(), ['★ Бонн']);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    await filterBy(tester, 'Все источники');
    expect(names(), ['★ Берлин', '★ Бонн']);
    expect(client.profiles, orderedEquals(original));
    expect(client.selected, 0);
    expect(calls, isEmpty);
    expect(directory.listSync(), isEmpty);
  });

  testWidgets('large-text menus and a removed subscription on a narrow phone', (
    tester,
  ) async {
    prepare();
    addSubscriptions();
    final longTitle = 'Длинное название ' * 6;
    client.subscriptions[0] = client.subscriptions.first.copyWith(
      title: longTitle,
    );
    await mount(tester, const Size(320, 568), scale: 2);
    await tab(tester, 1);
    expect(find.text('Все источники'), findsOneWidget);
    await filterBy(tester, longTitle);
    await sortBy(tester, 'По протоколу');
    expect(find.text(longTitle), findsOneWidget);
    expect(tester.takeException(), isNull);
    client.subscriptions.removeAt(0);
    client.profiles.removeWhere((profile) => profile.subscriptionId == 'a');
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Все источники'), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Бонн'),
        matching: find.byIcon(Icons.star),
      ),
      findsOneWidget,
    );
    expect(calls, isEmpty);
  });

  testWidgets(
    'a filtered row switches by profile identity and keeps the old tunnel on failure',
    (tester) async {
      prepare();
      addSubscriptions();
      status = {
        'state': 'running',
        'activeProfile': client.profiles.first.fingerprint,
      };
      client
        ..state = 'running'
        ..status = status;
      await mount(tester, const Size(360, 800));
      await tab(tester, 1);
      await filterBy(tester, 'Север');
      expect(find.byIcon(Icons.check_circle), findsNothing);
      expect(calls, isEmpty);
      await tester.tap(find.text('Амстердам'));
      await tester.pump();
      expect(requestedUri, client.profiles[2].uri);
      connected.completeError(
        const FormatException('Не удалось сменить сервер.'),
      );
      await tester.pumpAndSettle();
      expect(calls, ['connect', 'status']);
      expect(client.selected, 0);
      expect(find.text('Туннель запущен'), findsOneWidget);
      expect(find.text('Хельсинки'), findsOneWidget);
    },
  );

  testWidgets('active subscription follows label changes but not a new query', (
    tester,
  ) async {
    await tester.runAsync(() async => prepare());
    client.subscriptions.add(
      const Subscription(
        id: 'a',
        title: 'Север',
        url: 'https://example.invalid/a',
      ),
    );
    const server = 'trojan://fake@192.0.2.3:443?sni=';
    final active = parseProfile(
      '${server}one.invalid#Амстердам',
      subscriptionId: 'a',
    );
    client.profiles[0] = active;
    client
      ..state = 'running'
      ..status = {'state': 'running', 'activeProfile': active.fingerprint};
    await mount(tester, const Size(360, 800));
    expect(find.text('Амстердам'), findsOneWidget);

    Future<void> update(String uri) async {
      await tester.runAsync(
        () => HttpOverrides.runZoned(
          () => client.updateSubscription('a'),
          createHttpClient: (_) => _SubscriptionHttp(uri),
        ),
      );
      await tester.pumpAndSettle();
    }

    await update('${server}one.invalid#Осло');
    expect(find.text('Выбрать другой сервер'), findsNothing);
    expect(find.text('Осло'), findsOneWidget);
    expect(client.profiles.single.id, active.id);
    expect(
      Uri.decodeComponent(Uri.parse(client.exportProfile(0)).fragment),
      'Осло',
    );

    await update('${server}two.invalid#Осло');
    expect(client.profiles.single.uri, '${server}two.invalid#Осло');
    expect(find.text('Выбрать другой сервер'), findsOneWidget);

    // The replacement is selected locally, but it does not own the tunnel.
    await update('${server}two.invalid#Берлин');
    expect(client.profiles.single.uri, '${server}two.invalid#Берлин');
    expect(find.text('Выбрать другой сервер'), findsOneWidget);
    expect(client.activeProfile, active.fingerprint);
    expect(calls, isEmpty);
  });

  Future<void> tapAction(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    expect(tester.getSize(target).shortestSide, greaterThanOrEqualTo(48));
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> openQr(WidgetTester tester) async {
    await tapAction(tester, find.byTooltip('Действия с сервером'));
    await tapAction(
      tester,
      find.widgetWithText(PopupMenuItem<String>, 'QR-код'),
    );
    expect(find.textContaining('данные доступа'), findsOneWidget);
    expect(find.byType(QrImageView), findsNothing);
  }

  final revealQr = find.widgetWithText(FilledButton, 'Показать');
  final closeQr = find.widgetWithText(TextButton, 'Закрыть');

  testWidgets('QR uses the filtered row and exported label after reordering', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    prepare();
    const server = 'trojan://synthetic@192.0.2.3:443?sni=qr.invalid';
    client.profiles.add(parseProfile('$server#Old').copyWith(name: 'Lab QR'));
    await mount(tester, const Size(360, 800));
    await tab(tester, 1);
    await tester.enterText(find.byType(TextField), 'Lab');
    await tester.pumpAndSettle();
    await openQr(tester);
    await tapAction(tester, find.widgetWithText(TextButton, 'Отмена'));
    expect(find.byType(QrImageView), findsNothing);
    await openQr(tester);
    client.profiles.insert(0, parseProfile('socks5://192.0.2.8:1080#Lab'));
    client.selected = 1;
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tapAction(tester, revealQr);
    expect(find.bySemanticsLabel('QR-код профиля'), findsOneWidget);
    final paint = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byType(QrImageView),
        matching: find.byType(CustomPaint),
      ),
    );
    final expected = QrPainter(
      data: '$server#Lab%20QR',
      version: QrVersions.auto,
      gapless: true,
    );
    await tester.runAsync(() async {
      final actual = await (paint.painter! as QrPainter).toImageData(256);
      final reference = await expected.toImageData(256);
      expect(actual!.buffer.asUint8List(), reference!.buffer.asUint8List());
    });
    expect(find.textContaining('synthetic'), findsNothing);
    expect(client.selected, 1);
    expect(calls, isEmpty);
    await tapAction(tester, closeQr);
    expect(find.byType(QrImageView), findsNothing);
  });

  testWidgets('QR of an active server requires fresh consent on resume', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    prepare();
    status = {
      'state': 'running',
      'activeProfile': client.profiles.first.fingerprint,
    };
    client
      ..state = 'running'
      ..status = status;
    await mount(tester, const Size(320, 568), scale: 2);
    await tab(tester, 1);
    await openQr(tester);
    await tapAction(tester, revealQr);
    expect(find.byType(QrImageView), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byType(QrImageView), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsNothing);
    await tapAction(tester, revealQr);
    expect(find.byType(QrImageView), findsOneWidget);
    client.profiles.clear();
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsNothing);
    expect(find.textContaining('изменился или удалён'), findsOneWidget);
    await tapAction(tester, closeQr);
  });

  testWidgets('QR rejects changed credentials and oversized payloads', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    prepare();
    await mount(tester, const Size(700, 320));
    await tab(tester, 1);
    await tapAction(tester, find.byTooltip('Действия с сервером'));
    client.profiles[0] = client.profiles.single.copyWith(name: 'New label');
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tapAction(
      tester,
      find.widgetWithText(PopupMenuItem<String>, 'QR-код'),
    );
    expect(revealQr, findsNothing);
    expect(find.textContaining('изменился или удалён'), findsOneWidget);
    await tapAction(tester, closeQr);
    await openQr(tester);
    client.profiles[0] = client.profiles.single.copyWith(
      uri: 'trojan://${'x' * 3000}@192.0.2.1:443',
    );
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(revealQr, findsNothing);
    expect(find.textContaining('изменился или удалён'), findsOneWidget);
    await tapAction(tester, closeQr);
    await openQr(tester);
    await tapAction(tester, revealQr);
    expect(find.textContaining('слишком длинный'), findsOneWidget);
    expect(find.byType(QrImageView), findsNothing);
    expect(find.textContaining('trojan://'), findsNothing);
    await tapAction(tester, closeQr);
  });

  testWidgets('a failed switch from search shows the preserved session', (
    tester,
  ) async {
    prepare();
    client.profiles.add(parseProfile('trojan://fake@192.0.2.2:443#Берлин'));
    status = {
      'state': 'running',
      'activeProfile': client.profiles.first.fingerprint,
      'verified': false,
    };
    client
      ..state = 'running'
      ..status = status;
    await mount(tester, const Size(360, 800));
    await tab(tester, 1);
    await tester.enterText(find.byType(TextField), 'Берлин');
    await tester.pumpAndSettle();
    expect(find.text('Хельсинки'), findsNothing);
    await tester.tap(
      find.descendant(of: find.byType(ListTile), matching: find.text('Берлин')),
    );
    await tester.pump();
    connected.completeError(
      const FormatException('Не удалось сменить сервер.'),
    );
    await tester.pumpAndSettle();
    expect(calls, ['connect', 'status']);
    expect(client.selected, 0);
    expect(find.text('Туннель запущен'), findsOneWidget);
    expect(find.text('Соединение проверено'), findsNothing);
    final current = find.byKey(const ValueKey('quick-server'));
    expect(
      find.descendant(of: current, matching: find.text('Хельсинки')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: current, matching: find.text('Берлин')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byKey(ObjectKey(client.profiles[1])),
        matching: find.text('Берлин'),
      ),
      findsOneWidget,
    );
    expect(find.text('Не удалось сменить сервер.'), findsWidgets);
  });

  testWidgets('a double tap across a quick stop cannot restart Android VPN', (
    tester,
  ) async {
    prepare();
    client.state = 'reconnecting';
    await mount(tester, const Size(360, 800));
    final button = find.byKey(power);
    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('VPN выключен'), findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    expect(calls, ['disconnect']);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(button);
    await tester.pump();
    expect(calls, ['disconnect', 'connect']);
    connected.complete({'state': 'running', 'verified': false});
    await tester.pumpAndSettle();
  });

  testWidgets('Android tap targets and accessibility labels', (tester) async {
    prepare();
    await mount(tester, const Size(390, 844));
    for (final page in [0, 1, 2, 3]) {
      await tab(tester, page);
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    }
  });

  testWidgets(
    'search keeps focus and filters when the keyboard resizes the window',
    (tester) async {
      prepare();
      client.profiles.add(parseProfile('trojan://fake@192.0.2.2:443#Берлин'));
      await mount(tester, const Size(320, 568));
      await tab(tester, 1);
      final search = find.byType(TextField);
      await tester.enterText(search, 'Берлин');
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(find.text('Хельсинки'), findsNothing);
      expect(find.text('Берлин'), findsWidgets);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(find.text('Хельсинки'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'empty state opens import and omits desktop-only QR and tray options',
    (tester) async {
      prepare();
      client.profiles.clear();
      await mount(tester, const Size(320, 568), scale: 2);
      await tester.tap(find.byKey(power));
      await tester.pumpAndSettle();
      expect(find.text('Сканировать'), findsNothing);
      expect(find.text('Вставить'), findsOneWidget);
      expect(find.text('Файл'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        'https://example.invalid/sub',
      );
      await tester.pumpAndSettle();
      expect(find.text('Добавить провайдера'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tab(tester, 3);
      expect(find.text('Системный прокси'), findsNothing);
      expect(tester.takeException(), isNull);
      expect(calls, isEmpty);
    },
  );

  for (final size in [
    const Size(320, 568),
    const Size(700, 320),
    const Size(1024, 1366),
  ]) {
    testWidgets('responsive layout and navigation at $size with large text', (
      tester,
    ) async {
      prepare();
      client.subscriptions.add(
        Subscription(
          id: 'provider',
          url: 'https://example.invalid/private',
          title: 'Длинное название ' * 6,
          upload: 2345678,
          download: 987123,
          total: 5671234567,
          lastUpdated: DateTime.utc(2025, 1, 12),
        ),
      );
      client.profiles.add(
        parseProfile(
          'trojan://fake@192.0.2.2:443#${'Длинное название сервера ' * 6}',
        ),
      );
      await mount(tester, size, scale: 2);
      for (final page in [1, 2, 3, 0]) {
        await tab(tester, page);
        expect(tester.takeException(), isNull, reason: 'page $page');
        for (final button in find.byType(NavigationDestination).evaluate()) {
          final target = tester.getSize(find.byWidget(button.widget));
          expect(target.shortestSide, greaterThanOrEqualTo(48));
        }
      }
      await tester.tap(find.byTooltip('Журнал VPN'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Example'), findsOneWidget);
      expect(calls, ['logs']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Android separates the connection endpoint, transport and SNI', (
    tester,
  ) async {
    prepare();
    client.profiles[0] = parseProfile(
      'vless://synthetic-key@192.0.2.1:443?security=tls&type=xhttp&serverName=front.example.org&host=cdn.example.org&path=%2Fprivate-path#North',
    );
    await mount(tester, const Size(350, 740), scale: 1.15);
    expect(find.text('SNI · front.example.org'), findsOneWidget);
    expect(find.textContaining('cdn.example.org'), findsNothing);
    expect(find.text('VLESS · XHTTP · TLS'), findsOneWidget);
    expect(find.textContaining('synthetic-key'), findsNothing);
    final routing = find.text('Маршрутизация');
    await tester.ensureVisible(routing);
    await tester.tap(routing);
    await tester.pumpAndSettle();
    expect(find.text('По правилам'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tab(tester, 1);
    expect(find.text('SNI · front.example.org'), findsOneWidget);
    expect(find.textContaining('cdn.example.org'), findsNothing);
    await tester.tap(find.byTooltip('Действия с сервером'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Параметры сервера'));
    await tester.pumpAndSettle();
    expect(find.text('192.0.2.1:443'), findsOneWidget);
    expect(find.text('front.example.org'), findsOneWidget);
    expect(find.text('SNI из профиля'), findsOneWidget);
    expect(find.text('Host / :authority'), findsOneWidget);
    expect(find.text('cdn.example.org'), findsOneWidget);
    // The full details sheet must keep the TLS identity and XHTTP
    // authority in separate fields and never reveal the URL or path.
    final rows = [
      'SNI из профиля',
      'front.example.org',
      'Host / :authority',
      'cdn.example.org',
    ].map((text) => tester.getTopLeft(find.text(text)).dy).toList();
    for (var i = 1; i < rows.length; i++) {
      expect(rows[i], greaterThan(rows[i - 1]));
    }
    expect(find.textContaining('synthetic-key'), findsNothing);
    expect(find.textContaining('private-path'), findsNothing);
    expect(find.textContaining('vless://'), findsNothing);
    expect(calls, isNot(contains('connect')));
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(find.text('Параметры сервера'), findsNothing);
  });

  testWidgets('Subscribed Android home keeps quick actions in reach', (
    tester,
  ) async {
    prepare();
    client.subscriptions.add(
      const Subscription(
        id: 'north',
        title: 'Север',
        url: 'https://example.invalid/north',
      ),
    );
    client.profiles[0] = parseProfile(
      'vless://11111111-1111-4111-8111-111111111111@192.0.2.1:443?security=tls&type=xhttp&sni=front.example.org#Хельсинки',
      subscriptionId: 'north',
    );
    await mount(tester, const Size(390, 844));
    final refresh = find.byKey(const ValueKey('home-refresh-north'));
    expect(refresh.hitTestable(), findsOneWidget);
    expect(tester.getSize(refresh).shortestSide, greaterThanOrEqualTo(48));
    expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
    for (final name in ['Пинг', 'Автоподбор']) {
      final button = find.widgetWithText(TextButton, name);
      expect(button.hitTestable(), findsOneWidget);
      expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
      expect(tester.widget<TextButton>(button).enabled, isTrue);
    }
    await expectLater(
      find.byKey(const ValueKey('mobile-view')),
      matchesGoldenFile('goldens/mobile-subscription-home.png'),
    );
    final check = find.text('Видны не все серверы?');
    await tester.ensureVisible(check);
    await tester.pumpAndSettle();
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, 'Полный список Xray'),
          )
          .selected,
      isTrue,
    );
    expect(client.subscriptions.single.fullXray, isFalse);
    expect(calls, isEmpty);
  }, skip: !Platform.isLinux);

  testWidgets('Active VPN keeps ping and refresh above compact navigation', (
    tester,
  ) async {
    prepare();
    client.subscriptions.add(
      const Subscription(
        id: 'north',
        title: 'Север',
        url: 'https://example.invalid/north',
      ),
    );
    client.profiles[0] = parseProfile(
      'vless://11111111-1111-4111-8111-111111111111@192.0.2.1:443?security=tls&type=xhttp&sni=front.example.org#Хельсинки',
      subscriptionId: 'north',
    );
    client
      ..state = 'running'
      ..mode = 'tun'
      ..status = {
        'activeProfile': client.profiles.first.fingerprint,
        'verified': false,
        'uptimeSeconds': 3182,
        'traffic': {
          'source': 'tun',
          'bytes': 1558000,
          'uploadRate': 297,
          'downloadRate': 16500,
        },
      };
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 48);
    addTearDown(tester.view.resetPadding);
    await mount(tester, const Size(360, 640));
    // Keep the picker reachable even when feedback covers the bottom of the feed.
    final selected = find.text('Хельсинки');
    expect(selected.hitTestable(), findsOneWidget);
    expect(
      tester.getBottomLeft(find.text('SNI · front.example.org')).dy,
      lessThan(tester.getTopLeft(find.widgetWithText(TextButton, 'Пинг')).dy),
    );
    final refresh = find.byKey(const ValueKey('home-refresh-north'));
    expect(refresh.hitTestable(), findsOneWidget);
    expect(tester.getSize(refresh).shortestSide, greaterThanOrEqualTo(48));
    expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
    for (final name in ['Пинг', 'Проверить HTTPS']) {
      final button = find.widgetWithText(TextButton, name);
      expect(button.hitTestable(), findsOneWidget);
      expect(tester.widget<TextButton>(button).enabled, isTrue);
    }
    expect(find.textContaining('example.com').hitTestable(), findsOneWidget);
    final hint = find.text('Автоподбор доступен при выключенном VPN');
    expect(
      tester.getBottomLeft(hint).dy,
      lessThanOrEqualTo(tester.getTopLeft(find.byType(NavigationBar)).dy),
    );
    expect(find.textContaining('Трафик VPN-интерфейса'), findsOneWidget);
    if (Platform.isLinux) {
      await expectLater(
        find.byKey(const ValueKey('mobile-view')),
        matchesGoldenFile('goldens/mobile-active-compact.png'),
      );
    }
    await tester.tap(find.text('Пинг'));
    await tester.pumpAndSettle();
    expect(calls.where((method) => method == 'endpointPing'), hasLength(1));
    expect(client.running, isTrue);
  });

  testWidgets('Velum Android active tunnel reference with bundled Noto fonts', (
    tester,
  ) async {
    prepare();
    client
      ..state = 'running'
      ..mode = 'tun'
      ..status = {'verified': false, 'uptimeSeconds': 3182};
    await mount(tester, const Size(390, 844));
    await expectLater(
      find.byKey(const ValueKey('mobile-view')),
      matchesGoldenFile('goldens/mobile-running.png'),
    );
  }, skip: !Platform.isLinux);
}
