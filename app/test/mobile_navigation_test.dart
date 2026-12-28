import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, body) async => throw StateError('Unexpected $method'),
      ) {
    state = 'disconnected';
    profiles.addAll([
      parseProfile('trojan://fake@192.0.2.1:443#Хельсинки'),
      parseProfile(
        'socks5://192.0.2.2:1080#Берлин',
        subscriptionId: 'n',
      ).copyWith(favorite: true),
      parseProfile(
        'trojan://fake@192.0.2.3:443?sni=example.org#Осло',
        subscriptionId: 'n',
      ),
    ]);
    subscriptions.add(
      const Subscription(
        id: 'n',
        title: 'Север',
        url: 'https://example.invalid/n',
        upload: 1 << 29,
        download: 1 << 30,
        total: 3 << 30,
        importSummary: 'Импортировано 2 из 2. Пропущено дублей 0.',
      ),
    );
  }
  final choices = <int>[];
  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    final id = 'sub-${stableId(text)}';
    lastImportSummary = 'Импортировано 184 из 184. Пропущено дублей 0.';
    subscriptions.add(
      Subscription(
        id: id,
        title: 'Север',
        url: text,
        importSummary: lastImportSummary,
      ),
    );
    profiles.addAll([
      for (var i = 1; i <= 184; i++)
        parseProfile('socks5://192.0.2.$i:1081#Новый$i', subscriptionId: id),
    ]);
    notifyListeners();
  }

  @override
  Future<void> activateProfile(int index) async {
    choices.add(index);
    selected = index;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const view = ValueKey('android-screen');
  late _Client client;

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

  // Windows and Linux rasterize the same bundled fonts differently. Keep
  // strict pixel equality on each renderer as well as the interaction checks.
  String golden(String screen) =>
      'goldens/mobile-$screen${Platform.isWindows ? '-windows' : ''}.png';

  setUp(() => client = _Client());
  tearDown(() => client.dispose());

  Future<void> mount(
    WidgetTester t, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      RepaintBoundary(
        key: view,
        child: MobileApp(client: client),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.ensureVisible(finder);
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  testWidgets(
    'second source opens from an already filtered tab without choosing a server',
    (t) async {
      client.selected = 1;
      final selected = client.profiles[client.selected];
      await mount(t, size: const Size(360, 640));
      final tabs = find.byType(NavigationDestination);
      await tap(t, tabs.at(1));
      final source = find.byType(DropdownButton<String>);
      await tap(t, source);
      await tap(t, find.text('Север').last);
      await t.enterText(find.byType(TextField), 'Бер');
      await t.pumpAndSettle();
      await tap(t, find.byTooltip('Добавить сервер или подписку'));
      await t.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        'https://example.invalid/private-source-key',
      );
      await t.pumpAndSettle();
      await tap(t, find.text('Добавить провайдера'));
      expect(t.widget<DropdownButton<String>>(source).value, 'n');
      expect(find.textContaining('private-source-key'), findsNothing);
      final feedback = find.byKey(const ValueKey('mobile-import-receipt'));
      expect(feedback, findsOneWidget);
      expect(
        find.descendant(of: feedback, matching: find.text('№2 Север')),
        findsOneWidget,
      );
      final open = find.widgetWithText(TextButton, 'Открыть серверы подписки');
      expect(t.getSize(open).height, greaterThanOrEqualTo(48));
      await tap(t, open);
      expect(feedback, findsNothing);
      expect(
        t.widget<DropdownButton<String>>(source).value,
        client.subscriptions.last.id,
      );
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(find.text('Новый1'), findsOneWidget);
      expect(find.text('Берлин'), findsNothing);
      await tap(t, tabs.first);
      final current = find.ancestor(
        of: find.text('Серверов в подписке · 2'),
        matching: find.bySubtype<TextButton>(),
      );
      expect(
        find.descendant(of: current, matching: find.text('№1 Север')),
        findsOneWidget,
      );
      expect(client.profiles[client.selected], same(selected));
      expect(client.choices, isEmpty);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'home counts open the promised list while tabs preserve filters',
    (t) async {
      client.subscriptions.add(
        const Subscription(
          id: 's',
          title: 'Юг',
          url: 'https://example.invalid/s',
        ),
      );
      client.profiles.add(
        parseProfile('socks5://192.0.2.7:1080#Мадрид', subscriptionId: 's'),
      );
      client.selected = 1;
      await mount(t);
      final home = find.byType(NavigationDestination).first;
      final servers = find.byType(NavigationDestination).at(1);
      final source = find.byType(DropdownButton<String>);
      final field = find.byType(TextField);
      String? scope() => t.widget<DropdownButton<String>>(source).value;
      String query() => t.widget<TextField>(field).controller!.text;

      await tap(t, servers);
      await tap(t, source);
      await tap(t, find.text('Юг').last);
      await t.enterText(field, 'Мад');
      await t.pumpAndSettle();
      await tap(t, home);
      await tap(t, servers);
      expect(scope(), 's');
      expect(query(), 'Мад');
      expect(find.text('Мадрид'), findsOneWidget);

      await tap(t, home);
      await tap(t, find.text('Серверов в подписке · 2'));
      expect(scope(), 'n');
      expect(query(), isEmpty);
      expect(find.text('Берлин'), findsOneWidget);
      expect(find.text('Осло'), findsOneWidget);
      expect(find.text('Мадрид'), findsNothing);
      await tap(t, find.byTooltip('Только избранные'));
      await t.enterText(field, 'Бер');
      await t.pumpAndSettle();
      await tap(t, home);
      await tap(t, find.text('Все серверы · 4'));
      expect(scope(), isNull);
      expect(query(), isEmpty);
      expect(find.text('Мадрид'), findsOneWidget);
      expect(find.text('Осло'), findsOneWidget);
      expect(find.text('Хельсинки'), findsOneWidget);
      expect(client.selected, 1);
      expect(client.choices, isEmpty);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('a save notice leaves the server tab usable immediately', (
    t,
  ) async {
    t.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    await mount(t, size: const Size(360, 640));
    final tab = find.byType(NavigationDestination).at(1);
    final bar = find.byType(NavigationBar);
    final bounds = t.getRect(bar);
    ScaffoldMessenger.of(t.element(tab)).showSnackBar(
      const SnackBar(content: Text('Проверенный список серверов сохранён.')),
    );
    await t.pumpAndSettle();
    expect(t.getRect(bar), bounds);
    expect(
      t.getRect(find.byType(SnackBar)).bottom,
      lessThanOrEqualTo(bounds.top),
    );
    await tap(t, tab);
    expect(find.byTooltip('Сортировка'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'Quick picker keeps search across keyboard changes and uses the selected profile',
    (t) async {
      await mount(t, size: const Size(320, 568), scale: 2);
      await tap(t, find.byKey(const ValueKey('quick-server')));
      expect(find.text('Выбор сервера'), findsOneWidget);
      expect(find.byTooltip('Действия с сервером'), findsNothing);
      expect(find.text('Пинг TCP'), findsNothing);
      await t.enterText(find.byType(TextField), 'Осло');
      t.view.viewInsets = const FakeViewPadding(bottom: 260);
      await t.pumpAndSettle();
      expect(find.text('Осло'), findsNWidgets(2));
      t.view.resetViewInsets();
      await t.pumpAndSettle();
      await tap(t, find.widgetWithText(ListTile, 'Осло'));
      expect(client.choices, [2]);
      expect(find.text('Выбор сервера'), findsNothing);
      expect(find.text('Осло'), findsOneWidget);
      expect(find.text('Маршрутизация'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'The quick picker keeps duplicate endpoints distinct across sources',
    (t) async {
      client.profiles.add(
        parseProfile(client.profiles.first.uri, subscriptionId: 'n'),
      );
      await mount(t);
      await tap(t, find.byKey(const ValueKey('quick-server')));
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
      await tap(t, find.byType(DropdownButton<String>));
      await tap(t, find.text('Север').last);
      expect(find.byIcon(Icons.check_circle), findsNothing);
      await tap(t, find.byTooltip('Закрыть выбор сервера'));
      expect(client.choices, isEmpty);
      expect(find.text('VPN выключен'), findsOneWidget);
    },
  );

  testWidgets(
    'Source groups never change stored order, empty filters have a way back',
    (t) async {
      final original = client.profiles.toList();
      await mount(t);
      await tap(t, find.byType(NavigationDestination).at(1));
      await tap(t, find.byTooltip('Сортировка'));
      await tap(
        t,
        find.widgetWithText(CheckedPopupMenuItem<String>, 'По источнику'),
      );
      expect(find.text('Север · 2'), findsOneWidget);
      expect(find.text('Добавлены вручную · 1'), findsOneWidget);
      await expectLater(find.byKey(view), matchesGoldenFile(golden('servers')));
      await tap(t, find.byTooltip('Только избранные'));
      await t.enterText(find.byType(TextField), 'нет');
      await t.pumpAndSettle();
      await tap(t, find.text('Сбросить фильтры'));
      expect(find.text('Север · 2'), findsOneWidget);
      expect(find.text('Добавлены вручную · 1'), findsOneWidget);
      expect(client.profiles, orderedEquals(original));
      expect(client.choices, isEmpty);
    },
  );

  testWidgets('Subscription limit is only measured with both counters', (
    t,
  ) async {
    await mount(t);
    await tap(t, find.byType(NavigationDestination).at(2));
    expect(find.text('Осталось 1.5 ГБ'), findsOneWidget);
    expect(
      t
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      .5,
    );
    await expectLater(
      find.byKey(view),
      matchesGoldenFile(golden('subscriptions')),
    );
    client.subscriptions[0] = const Subscription(
      id: 'n',
      title: 'Север',
      url: 'https://example.invalid/n',
      download: 2048,
      total: 10240,
    );
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('Получено · 2 КБ'), findsOneWidget);
    expect(find.text('Лимит · 10 КБ'), findsOneWidget);
  });

  testWidgets(
    'Tablet separates controls and selectors, Android package filter preserves identities',
    (t) async {
      const channel = MethodChannel('app.velum/apps');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final writes = <Object?>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'list') {
          return {
            'mode': 'only',
            'selected': ['org.example.one'],
            'apps': [
              {'name': 'org.example.one', 'label': 'Браузер', 'id': '1:one'},
              {'name': 'org.example.two', 'label': 'Браузер', 'id': '2:two'},
              {'name': 'org.example.mail', 'label': 'Почта', 'id': '3:mail'},
            ],
          };
        }
        expect(call.method, 'save');
        writes.add(call.arguments);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      client.exclusions = 'one.example, two.example\n\n';
      await mount(t, size: const Size(960, 720));
      expect(
        t.getRect(find.byKey(const ValueKey('arena-power'))).right,
        lessThan(t.getRect(find.byKey(const ValueKey('quick-server'))).left),
      );
      await tap(t, find.byType(NavigationDestination).at(3));
      expect(
        t.getCenter(find.text('Подключение')).dx,
        lessThan(t.getCenter(find.text('Сеть')).dx),
      );
      expect(find.text('Домены и сети · 2'), findsOneWidget);
      await tap(t, find.text('Приложения VPN'));
      await tap(t, find.text('org.example.two'));
      await tap(t, find.text('Показать выбранные'));
      expect(find.text('Почта'), findsNothing);
      expect(find.text('Браузер'), findsNWidgets(2));
      await t.enterText(find.byType(TextField), 'one');
      await t.pumpAndSettle();
      expect(find.text('org.example.two'), findsNothing);
      await tap(t, find.byTooltip('Очистить поиск'));
      expect(find.text('org.example.two'), findsOneWidget);
      t.view.physicalSize = const Size(320, 568);
      t.platformDispatcher.textScaleFactorTestValue = 2;
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final scope = t.getRect(find.byType(DropdownButtonFormField<String>));
      final selected = t.getRect(find.text('Только выбранные').first);
      expect(scope.contains(selected.center), isTrue);
      expect(selected.bottom, lessThanOrEqualTo(scope.bottom));
      await tap(t, find.text('Сохранить'));
      expect(writes, [
        {
          'mode': 'only',
          'identities': {
            'org.example.one': '1:one',
            'org.example.two': '2:two',
          },
        },
      ]);
    },
  );
}
