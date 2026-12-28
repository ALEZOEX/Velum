import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_diagnostics.dart';
import 'package:velum/mobile_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const vpn = MethodChannel('app.velum/vpn');
  final requests = <String>[];
  final copies = <String>[];
  late VelumClient client;
  var failCopy = false;

  setUp(() {
    requests.clear();
    copies.clear();
    failCopy = false;
    client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        requests.add(method);
        throw StateError('Unexpected $method');
      },
    )..state = 'disconnected';
    messenger.setMockMethodCallHandler(vpn, (call) async {
      requests.add(call.method);
      return null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        if (failCopy) throw PlatformException(code: 'private-error');
        copies.add(call.arguments['text'] as String);
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    messenger.setMockMethodCallHandler(vpn, null);
    client.dispose();
    expect(requests, isEmpty);
  });

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label);
    await t.ensureVisible(target);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets('Android settings open a scrollable report without probing', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    client
      ..message = 'Android не разрешил подключение VPN.'
      ..status = {'tunAllowed': true};
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: MobileSettings(client: client)),
      ),
    );
    await tap(t, 'Диагностика соединения');
    expect(find.textContaining('Нет разрешения VPN'), findsOneWidget);
    expect(find.textContaining('подтвердите запрос'), findsOneWidget);
    expect(copies, isEmpty);
    await tap(t, 'Скопировать сводку');
    expect(copies, ['VPN выключен\nПоследняя ошибка · Нет разрешения VPN']);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.text('Диагностика соединения'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('Only fixed labels leave the current session on explicit copy', (
    t,
  ) async {
    const secret = 'private.example';
    client
      ..state = 'running'
      ..profiles.add(parseProfile('trojan://fake@$secret:443#SecretServer'))
      ..logs.add({'message': 'SecretLog'})
      ..settings['dns'] = 'https://$secret/'
      ..exclusions = '192.0.2.1'
      ..status = {
        'activeProfile': 'SecretId',
        'apps': ['org.private.mail'],
        'uptimeSeconds': 123,
        'traffic': {'source': 'uid', 'bytes': 2048},
        'error': 'Разрешение VPN отозвано. $secret',
      }
      ..message =
          'Нет доступной сети. Проверьте Wi-Fi или мобильные данные.\n$secret';
    await t.pumpWidget(MaterialApp(home: MobileDiagnostics(client: client)));
    expect(find.textContaining('00:02:03'), findsOneWidget);
    expect(find.textContaining('2 КБ'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsOneWidget);
    expect(find.textContaining(secret), findsNothing);
    expect(copies, isEmpty);
    await tap(t, 'Скопировать сводку');
    expect(copies, [
      'Туннель запущен\nДоступ в интернет не проверен\nСчётчик · приложение (UID)',
    ]);
    expect(find.text('Сводка скопирована'), findsOneWidget);

    client
      ..status['traffic'] = {'source': 'tun', 'bytes': 4096}
      ..notifyListeners();
    await t.pumpAndSettle();
    expect(find.textContaining('4 КБ'), findsOneWidget);
    expect(find.textContaining('служебные запросы'), findsNothing);
    client
      ..status['traffic'] = {'source': secret, 'bytes': 4096}
      ..notifyListeners();
    await t.pumpAndSettle();
    expect(find.textContaining('Счётчик · нет данных'), findsOneWidget);
    expect(find.textContaining('4 КБ'), findsNothing);
    expect(copies, hasLength(1));

    // A failed poll preserves the old fields. Never reuse them as live data.
    client
      ..status['traffic'] = {'source': 'tun', 'bytes': 4096}
      ..status['verified'] = true
      ..status['scopeInvalid'] = true
      ..state = 'offline'
      ..notifyListeners();
    await t.pumpAndSettle();
    expect(find.textContaining('00:02:03'), findsNothing);
    expect(find.textContaining('4 КБ'), findsNothing);
    await tap(t, 'Скопировать сводку');
    expect(copies.last, 'Статус VPN неизвестен');
    expect(t.takeException(), isNull);
  });

  testWidgets(
    'Android routes are requested only on tap and stay out of copies',
    (t) async {
      final calls = <String>[];
      final android = VelumClient.android(
        directory: Directory('unused'),
        request: (method, body) async {
          calls.add(method);
          return {
            'entries': [
              {'count': 2, 'host': 'private.invalid'},
            ],
          };
        },
      )..state = 'running';
      addTearDown(android.dispose);
      await t.pumpWidget(MaterialApp(home: MobileDiagnostics(client: android)));
      expect(calls, isEmpty);
      await tap(t, 'Активные маршруты');
      expect(calls, ['routes']);
      expect(find.text('Путь не определён · 2'), findsOneWidget);
      expect(find.textContaining('правила выбранного профиля'), findsOneWidget);
      expect(find.textContaining('private.invalid'), findsNothing);
      expect(copies, isEmpty);
      await tap(t, 'Закрыть');
      await tap(t, 'Скопировать сводку');
      expect(copies, [
        'Туннель запущен\nДоступ в интернет не проверен\nСчётчик · нет данных',
      ]);
      android
        ..state = 'reconnecting'
        ..notifyListeners();
      await t.pumpAndSettle();
      expect(find.text('Активные маршруты'), findsNothing);
      expect(calls, ['routes']);
    },
  );

  testWidgets('A retained tunnel still explains rejected Android settings', (
    t,
  ) async {
    client
      ..state = 'running'
      ..message = 'Для WireGuard выберите «Все приложения» в настройках VPN.';
    await t.pumpWidget(MaterialApp(home: MobileDiagnostics(client: client)));
    expect(find.text('Туннель запущен'), findsOneWidget);
    expect(
      find.textContaining('Чтобы сохранить выбор приложений'),
      findsOneWidget,
    );
    client
      ..message =
          'Не удалось подключить WireGuard. Проверьте профиль и настройки VPN.'
      ..notifyListeners();
    await t.pump();
    expect(
      find.textContaining('Чтобы сохранить выбор приложений'),
      findsNothing,
    );
    client
      ..message =
          'Для изменения MTU, IPv6 или приложений сначала отключите VPN.'
      ..notifyListeners();
    await t.pump();
    expect(
      find.textContaining('Настройки туннеля не применены'),
      findsOneWidget,
    );
    expect(
      find.textContaining('отключите VPN и подключитесь снова'),
      findsOneWidget,
    );
  });

  testWidgets('Network and app policy recovery need different next steps', (
    t,
  ) async {
    client
      ..state = 'reconnecting'
      ..status = {
        'error': 'Нет доступной сети. Проверьте Wi-Fi или мобильные данные.',
      };
    await t.pumpWidget(MaterialApp(home: MobileDiagnostics(client: client)));
    expect(find.textContaining('Нет доступной сети'), findsOneWidget);
    expect(find.textContaining('авторизации'), findsOneWidget);
    client
      ..status['scopeInvalid'] = true
      ..notifyListeners();
    await t.pumpAndSettle();
    expect(find.textContaining('Туннель приостановлен'), findsOneWidget);
    expect(find.textContaining('Приложения VPN'), findsOneWidget);
    expect(find.textContaining('авторизации'), findsNothing);
    failCopy = true;
    await tap(t, 'Скопировать сводку');
    expect(find.text('Не удалось скопировать сводку'), findsOneWidget);
    expect(find.textContaining('private-error'), findsNothing);
    expect(copies, isEmpty);
  });
}
