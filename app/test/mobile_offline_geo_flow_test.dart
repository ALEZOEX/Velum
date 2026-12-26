import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_routing.dart';
import 'package:velum/route_profiles.dart';

class _Client extends VelumClient {
  _Client({required super.request})
    : super.android(directory: Directory('unused'));

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  testWidgets('Android imports five games offline and restores two', (
    tester,
  ) async {
    final files = {
      'geoip:ru': '{"rules":[{"ip_cidr":["192.0.2.0/24"]}]}',
      for (final game in ['steam', 'epicgames', 'riot', 'xbox', 'playstation'])
        'geosite:$game': '{"rules":[{"domain":["$game.test"]}]}',
    };
    final installed = {'geoip:ru', 'geosite:steam', 'geosite:epicgames'};
    final missing = files.keys.toSet().difference(installed);
    final unexpected = <String>[];
    final client = _Client(
      request: (method, body) async {
        if (method == 'geodata/import' && body != null) {
          final id = body['id'] as String;
          if (!installed.add(id)) unexpected.add(id);
        } else if (method != 'geodata' || body != null) {
          unexpected.add(method);
        }
        return {
          'entries': [
            for (final file in files.entries)
              {
                'id': file.key,
                'count': 1,
                'size': file.value.length,
                'sha256': sha256.convert(utf8.encode(file.value)).toString(),
                'version': 'a' * 40,
                'installed': installed.contains(file.key),
                if (installed.contains(file.key)) ...{
                  'installedVersion': 'a' * 40,
                  'installedSha256': sha256
                      .convert(utf8.encode(file.value))
                      .toString(),
                },
              },
          ],
        };
      },
    )..state = 'disconnected';
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();

    String example(String name) =>
        File('../docs/examples/routing/$name-proxy-ru-direct.json')
            .readAsStringSync();
    final original = RouteProfile.import(
      example('games'),
      android: true,
      catalog: client.routeCatalog,
    );
    client.settings.addAll(RoutingProfiles(original, []).patch());
    final five = example('five-games');
    final name = jsonDecode(five)['name'] as String;
    final bundle = jsonEncode([
      'velum-geo-v1',
      for (final id in missing) files[id],
    ]);
    final picks = [five, bundle];
    const channel = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'pickGeo') unexpected.add(call.method);
      return utf8.encode(picks.removeAt(0));
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListView(children: [MobileRouting(client: client)]),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.tap(target.hitTestable());
      await tester.pumpAndSettle();
    }

    Future<void> importFile() async {
      await tap(find.byTooltip('Действия с профилем'));
      await tap(find.text('Импорт из файла'));
    }

    Future<void> select(String profile, int count) async {
      await tap(find.text('Выбор профиля · 2'));
      await tap(find.text(profile));
      await tap(find.text('Выбрать профиль'));
      expect(find.text(profile).hitTestable(), findsOneWidget);
      await tap(find.byTooltip('Назад'));
      expect(
        find
            .textContaining(
              'Сохранённый профиль · $profile\nПо правилам ($count)',
            )
            .hitTestable(),
        findsOneWidget,
      );
      expect(find.text('Проверить геобазы'), findsNothing);
    }

    await tap(find.text('Профили маршрутизации'));
    await importFile();
    await tap(find.text('Открыть геобазы'));
    expect(find.text('Продолжить импорт профиля'), findsNothing);
    await tap(find.text('Выбрать для импорта (3)'));
    expect(find.text('Скачать выбранные (3)'), findsOneWidget);
    await tap(find.byTooltip('Отменить выбор'));
    await tester.tap(find.byTooltip('Импорт геобаз из файла').hitTestable());
    // The catalog progress indicator keeps animating behind the dialog.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(installed.intersection(missing), isEmpty);
    expect(find.text('Продолжить импорт профиля'), findsNothing);
    await tap(find.text('Установить (3)'));
    expect(find.text('Установлено из файла — 3 из 3.'), findsWidgets);
    expect(find.textContaining('Выбрать для импорта'), findsNothing);
    expect(find.text('Имя нового профиля'), findsNothing);
    await tap(find.text('Продолжить импорт профиля'));
    expect(find.text('Имя нового профиля'), findsOneWidget);
    expect(picks, isEmpty);
    await tap(find.text('Сохранить'));
    expect(find.text(original.name).hitTestable(), findsOneWidget);
    await select(name, 6);
    expect(client.settings['rules'], jsonDecode(five)['rules']);
    await tap(find.text('Профили маршрутизации'));
    await select(original.name, 3);
    expect(client.settings['rules'], original.rules);
    expect(unexpected, isEmpty);
    expect(picks, isEmpty);
  });
}
