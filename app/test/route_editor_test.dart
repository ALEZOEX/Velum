import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_settings.dart';
import 'package:velum/route_rules.dart';
import 'package:velum/route_profiles.dart';

import 'happ_clipboard_fixture.dart';
import 'incy_clipboard_fixture.dart';

class _Client extends VelumClient {
  _Client() : super(directory: Directory('unused'));
  _Client.android()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) async => throw StateError('Unexpected command'),
      );

  int downloads = 0;
  @override
  Future<RouteProfile> downloadRouting(Uri url) async {
    expect(url.host, 'example.org');
    downloads++;
    return RouteProfile('Provider', 'rules', [
      {
        'type': 'domain',
        'value': 'name.example',
        'action': downloads == 1 ? 'proxy' : 'direct',
      },
    ]);
  }

  RouteCatalog installed = const {};
  @override
  RouteCatalog get routeCatalog => installed;
  void updateRouteCatalog(RouteCatalog value) {
    installed = value;
    notifyListeners();
  }

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  late _Client client;
  Future<void> mount(
    WidgetTester tester, {
    bool android = false,
    Size size = const Size(900, 900),
    double scale = 1,
    RouteCatalog catalog = const {},
  }) async {
    client = android ? _Client.android() : _Client();
    client.updateRouteCatalog(catalog);
    client.state = 'disconnected';
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: android
              ? MobileSettings(client: client)
              : ArenaRouting(client: client, onBack: () {}),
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

  Future<void> button(WidgetTester tester, String text) =>
      tap(tester, find.text(text).last);
  Future<void> input(WidgetTester tester, String label, String value) async {
    final field = find.byKey(ValueKey(label));
    await tester.ensureVisible(field);
    await tester.enterText(field, value);
    await tester.pumpAndSettle();
  }

  Future<void> action(WidgetTester tester, String text) async {
    await tap(tester, find.byTooltip('Действия с профилем'));
    await button(tester, text);
  }

  testWidgets(
    'a feed never selects itself, and an update requires explicit review',
    (tester) async {
      await mount(tester);
      await action(tester, 'Подписка на правила');
      await input(tester, 'HTTPS-ссылка', 'https://example.org/private');
      await button(tester, 'Проверить');
      await button(tester, 'Сохранить');
      expect(find.textContaining('private'), findsNothing);
      await button(tester, 'Добавить');
      expect(client.settings['routeProfile'], defaultRouteProfile);
      expect(client.routeFeeds['Provider'], 'https://example.org/private');
      for (final act in ['Отмена', 'Обновить']) {
        await button(tester, defaultRouteProfile);
        await tap(tester, find.byTooltip('Обновить подписку Provider'));
        expect(find.textContaining('Напрямую ·'), findsOneWidget);
        await button(tester, act);
        expect(client.settings['routeProfile'], defaultRouteProfile);
        expect(
          client.settings['routeProfiles'].single['rules'].single['action'],
          act == 'Отмена' ? 'proxy' : 'direct',
        );
      }
      await button(tester, defaultRouteProfile);
      await tap(tester, find.byTooltip('Удалить профиль Provider'));
      expect(
        find.textContaining('сохранённая ссылка подписки'),
        findsOneWidget,
      );
      await button(tester, 'Отмена');
      expect(client.routeFeeds['Provider'], 'https://example.org/private');
      await button(tester, defaultRouteProfile);
      await tap(tester, find.byTooltip('Удалить профиль Provider'));
      await button(tester, 'Удалить');
      expect(client.routeFeeds, isEmpty);
    },
  );

  testWidgets(
    'preset controls put the chosen resource first and preserve the original',
    (tester) async {
      await mount(tester, android: true, size: const Size(360, 720));
      await button(tester, 'Профили маршрутизации');
      await button(tester, 'Готовые режимы');
      await button(tester, 'Только выбранные через VPN');
      await input(tester, 'Ресурсы', '192.0.2.0/24');
      await button(tester, 'Продолжить');
      await button(tester, 'Сохранить');
      expect(
        client.settings['routeProfiles'].single['name'],
        defaultRouteProfile,
      );
      expect(client.settings['rules'].first['action'], 'proxy');
      expect(client.settings['rules'].last['action'], 'direct');
      await button(tester, 'Добавить правило');
      await input(tester, 'Домен и поддомены', 'example.org');
      await button(tester, 'Сохранить');
      expect(client.settings['rules'][1]['type'], 'domain');
      expect(client.settings['rules'].last['value'], 'udp');
    },
  );

  testWidgets(
    'phone editor persists a single host without widening its scope',
    (tester) async {
      await mount(tester, android: true, size: const Size(360, 720));
      await button(tester, 'Профили маршрутизации');
      await button(tester, 'По правилам');
      await button(tester, 'Добавить правило');
      await tap(tester, find.byType(DropdownButtonFormField<String>).first);
      await button(tester, 'Точный домен');
      await input(tester, 'Точный домен', 'Api.Example.org');
      await button(tester, 'Сохранить');
      expect(client.settings['rules'].single, {
        'type': 'domainExact',
        'value': 'api.example.org',
        'action': 'direct',
      });
      await tap(tester, find.byTooltip('Изменить правило №1'));
      expect(find.byKey(const ValueKey('Точный домен')), findsOneWidget);
      await button(tester, 'Отмена');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('desktop first match follows add, edit, move and delete', (
    tester,
  ) async {
    await mount(tester);
    await button(tester, 'По правилам');
    expect(client.settings['routeMode'], 'rules');
    for (final value in ['example.org', 'api.example.org']) {
      await button(tester, 'Добавить правило');
      await input(tester, 'Домен и поддомены', value);
      await button(tester, 'Сохранить');
    }
    expect(find.textContaining('Не сработает'), findsOneWidget);
    await tap(tester, find.byTooltip('Изменить правило №2'));
    await tap(tester, find.byType(DropdownButtonFormField<String>).last);
    await button(tester, 'Блокировать');
    await button(tester, 'Сохранить');
    await tap(tester, find.byTooltip('Поднять правило №2'));
    expect(client.settings['rules'][0]['action'], 'block');
    expect(find.textContaining('Не сработает'), findsNothing);
    await button(tester, 'Симуляция');
    expect(find.textContaining('Локальный расчёт'), findsOneWidget);
    await input(tester, 'Домен', 'test.api.example.org');
    await button(tester, 'Проверить');
    expect(find.text('Правило №1 · Блокировать'), findsOneWidget);
    await button(tester, 'Отмена');
    await tap(tester, find.byTooltip('Удалить правило №1'));
    await button(tester, 'Отмена');
    expect(client.settings['rules'], hasLength(2));
    await tap(tester, find.byTooltip('Удалить правило №1'));
    await button(tester, 'Удалить');
    expect(client.settings['rules'], hasLength(1));
    expect(client.settings['rules'][0]['value'], 'example.org');
  });

  for (final android in [false, true]) {
    testWidgets('range feedback follows priority changes (Android $android)', (
      tester,
    ) async {
      await mount(
        tester,
        android: android,
        size: Size(android ? 340 : 800, 920),
      );
      await client.saveSettings({
        'routeMode': 'rules',
        'rules': [
          {'type': 'port', 'value': '1-100', 'action': 'block'},
          {'type': 'port', 'value': '101-200', 'action': 'direct'},
          {'type': 'port', 'value': '1-200', 'action': 'proxy'},
        ],
      });
      await tester.pumpAndSettle();
      if (android) await button(tester, 'Профили маршрутизации');
      final blocked = find.textContaining('покрывают правила №1, №2');
      await tester.scrollUntilVisible(
        blocked,
        150,
        scrollable: find
            .descendant(
              of: find.byType(ArenaRouting),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(blocked, findsOneWidget);
      await tap(tester, find.byTooltip('Поднять правило №3'));
      expect(blocked, findsNothing);
      expect(
        find.textContaining(
          'Для порта 1 раньше совпадёт правило №1 · Блокировать',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining('Раньше совпадёт правило №2 · Через прокси'),
        findsOneWidget,
      );
      await tap(tester, find.byTooltip('Поднять правило №2'));
      expect(find.textContaining('Частичное пересечение'), findsNothing);
      expect(
        find.textContaining('Раньше совпадёт правило №1 · Через прокси'),
        findsNWidgets(2),
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final android in [false, true]) {
    testWidgets(
      'Happ clipboard copy requires review and save (Android $android)',
      (tester) async {
        await mount(
          tester,
          android: android,
          size: android ? const Size(320, 568) : const Size(900, 900),
          scale: android ? 1.75 : 1,
        );
        if (android) await button(tester, 'Профили маршрутизации');
        final original = jsonEncode(client.settings);
        for (final confirm in [false, true]) {
          await action(tester, 'Импорт JSON или ссылки');
          await input(
            tester,
            'JSON или ссылка',
            happClipboardLink({'Unknown': true}),
          );
          await button(tester, 'Продолжить');
          expect(find.textContaining('неподдерживаемые поля'), findsOneWidget);
          expect(find.text('Перенести только правила'), findsNothing);
          await input(tester, 'JSON или ссылка', happClipboardLink());
          await button(tester, 'Продолжить');
          expect(find.textContaining('DNS-сервера Happ'), findsOneWidget);
          expect(find.textContaining('DnsHosts'), findsOneWidget);
          expect(find.textContaining('GeoIP и GeoSite'), findsOneWidget);
          expect(find.textContaining('198.51.100.10'), findsOneWidget);
          expect(find.textContaining('.invalid'), findsNothing);
          expect(jsonEncode(client.settings), original);
          await button(tester, confirm ? 'Перенести только правила' : 'Отмена');
          expect(jsonEncode(client.settings), original);
          if (!confirm) {
            expect(find.text('Имя нового профиля'), findsNothing);
            continue;
          }
          await button(tester, 'Сохранить');
          expect(client.settings['routeProfile'], defaultRouteProfile);
          expect(client.settings['rules'], isEmpty);
          expect(client.routeFeeds, isEmpty);
          expect(client.settings['routeProfiles'].single, {
            'name': 'VelumLab',
            'routeMode': 'rules',
            'rules': [
              {
                'type': 'domain',
                'action': 'block',
                'value': 'block.example.org',
              },
              {
                'type': 'domain',
                'action': 'proxy',
                'value': 'proxy.example.org',
              },
              {'type': 'ip', 'action': 'direct', 'value': '198.51.100.10'},
            ],
          });
          expect(tester.takeException(), isNull);
        }
      },
    );
  }

  testWidgets(
    'INCY review warns only for an active private bypass and saves an inactive copy',
    (tester) async {
      await mount(tester);
      final original = jsonEncode(client.settings);
      for (final bypass in [false, true]) {
        await action(tester, 'Импорт JSON или ссылки');
        await input(
          tester,
          'JSON или ссылка',
          jsonEncode({...incyClipboardFixture, 'bypassPrivateIPs': bypass}),
        );
        await button(tester, 'Продолжить');
        expect(
          find.textContaining('bypassPrivateIPs'),
          bypass ? findsOneWidget : findsNothing,
        );
        expect(find.textContaining('DNS-сервера INCY'), findsOneWidget);
        expect(find.textContaining('Служебные данные'), findsOneWidget);
        expect(find.textContaining('GeoIP и GeoSite'), findsOneWidget);
        expect(find.textContaining('192.0.2.0/24'), findsOneWidget);
        expect(find.textContaining('.invalid'), findsNothing);
        await button(tester, bypass ? 'Перенести только правила' : 'Отмена');
        expect(jsonEncode(client.settings), original);
      }
      await button(tester, 'Сохранить');
      expect(client.settings['routeProfile'], defaultRouteProfile);
      expect(client.settings['rules'], isEmpty);
      expect(client.routeFeeds, isEmpty);
      expect(client.settings['routeProfiles'].single['rules'], hasLength(3));
      expect(jsonEncode(client.settings), isNot(contains('.invalid')));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'explicit import adds an inactive profile and export excludes settings',
    (tester) async {
      // The export dialog hides even the plaintext preview without focus.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await mount(tester);
      await action(tester, 'Импорт JSON или ссылки');
      const label = 'JSON или ссылка';
      const sample = {
        'format': 'velum-routing',
        'name': 'Работа',
        'routeMode': 'rules',
        'rules': [
          {'type': 'port', 'action': 'proxy', 'value': '443'},
        ],
      };
      await input(tester, label, jsonEncode({...sample, 'systemProxy': true}));
      await button(tester, 'Продолжить');
      expect(client.settings['routeProfiles'], isEmpty);
      await input(tester, label, jsonEncode(sample));
      await button(tester, 'Продолжить');
      await button(tester, 'Сохранить');
      expect(client.settings['routeProfile'], 'Основной');
      await button(tester, 'Основной');
      await button(tester, 'Работа');
      expect(client.settings['routeMode'], 'rules');
      expect(client.settings['rules'], sample['rules']);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await action(tester, 'Экспорт JSON');
      expect(copied, isNull);
      expect(find.text('Показать QR-код'), findsOneWidget);
      await button(tester, 'Скопировать JSON');
      expect(jsonDecode(copied!), sample);
      await action(tester, 'Переименовать');
      await input(tester, 'Имя профиля', 'Дом');
      await button(tester, 'Сохранить');
      await button(tester, 'Дом');
      await button(tester, 'Основной');
      expect(client.settings['routeMode'], 'global');
      await button(tester, 'Основной');
      await tap(tester, find.byTooltip('Удалить профиль Дом'));
      await button(tester, 'Удалить');
      expect(client.settings['routeProfiles'], isEmpty);
    },
  );

  for (final size in [const Size(320, 568), const Size(700, 320)]) {
    testWidgets(
      'Android narrow editor at $size hides processes and unavailable geos',
      (tester) async {
        await mount(tester, android: true, size: size, scale: 1.75);
        await button(tester, 'Профили маршрутизации');
        expect(find.textContaining('DNS перехватывается'), findsOneWidget);
        await button(tester, 'Добавить правило');
        await tap(tester, find.byType(DropdownButtonFormField<String>).first);
        expect(find.text('Процесс'), findsNothing);
        expect(find.text('GeoIP'), findsNothing);
        await button(tester, 'Порт или диапазон');
        await input(tester, 'Порт или диапазон', '0');
        await button(tester, 'Сохранить');
        expect(find.textContaining('Введите порт'), findsOneWidget);
        await input(tester, 'Порт или диапазон', '1000-1100');
        await button(tester, 'Сохранить');
        expect(client.settings['rules'][0]['value'], '1000-1100');
        await button(tester, 'Симуляция');
        expect(find.text('Процесс'), findsNothing);
        await input(tester, 'Порт', '1001');
        await button(tester, 'Проверить');
        expect(find.textContaining('Совпадений нет'), findsOneWidget);
        await button(tester, 'Отмена');
        await tap(tester, find.byTooltip('Назад'));
        expect(find.byType(ArenaRouting), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('catalog only offers verified IDs and notices a removal', (
    tester,
  ) async {
    await mount(
      tester,
      catalog: {
        'geosite': {'example_test'},
      },
    );
    await button(tester, 'Добавить правило');
    await tap(tester, find.byType(DropdownButtonFormField<String>).first);
    expect(find.text('Процесс'), findsOneWidget);
    expect(find.text('GeoIP'), findsNothing);
    await button(tester, 'GeoSite');
    await tap(tester, find.byType(DropdownButtonFormField<String>).at(1));
    await button(tester, 'example_test');
    client.updateRouteCatalog({});
    await button(tester, 'Сохранить');
    expect(find.textContaining('Установите проверенный набор'), findsOneWidget);
    expect(client.settings['rules'], isEmpty);
    client.updateRouteCatalog({
      'geosite': {'example_test'},
    });
    await button(tester, 'Сохранить');
    expect(client.settings['rules'][0]['type'], 'geosite');
    client.updateRouteCatalog({});
    await tester.pumpAndSettle();
    expect(find.textContaining('Набор не установлен'), findsOneWidget);
  });

  testWidgets(
    'a malformed local value is masked and its action survives repair',
    (tester) async {
      await mount(tester);
      await client.saveSettings({
        'routeMode': 'rules',
        'rules': [
          {
            'type': 'domain',
            'value': 'https://sensitive.invalid',
            'action': 'block',
          },
        ],
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('В старых правилах'), findsOneWidget);
      expect(find.textContaining('sensitive'), findsNothing);
      await tap(tester, find.byTooltip('Изменить правило №1'));
      expect(find.textContaining('sensitive'), findsNothing);
      await input(tester, 'Домен и поддомены', 'example.org');
      await button(tester, 'Сохранить');
      expect(client.settings['rules'][0], {
        'type': 'domain',
        'value': 'example.org',
        'action': 'block',
      });
      expect(find.textContaining('В старых правилах'), findsNothing);
      await action(tester, 'Создать профиль');
      await input(tester, 'Имя профиля', 'Тест');
      await button(tester, 'Сохранить');
      expect(client.settings['routeProfile'], 'Тест');
      expect(client.settings['rules'], isEmpty);
      await button(tester, 'Тест');
      await button(tester, 'Основной');
      expect(client.settings['rules'][0]['value'], 'example.org');
    },
  );
}
