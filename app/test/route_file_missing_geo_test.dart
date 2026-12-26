import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';

class _Client extends VelumClient {
  _Client({required super.request})
    : super.android(directory: Directory('unused'));

  int saves = 0;

  void changeProfile() {
    settings = {...settings, 'routeProfile': 'Other'};
    notifyListeners();
  }

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    saves++;
    settings = {...settings, ...value};
    notifyListeners();
  }
}

enum _Change {
  catalogClosed,
  installedSetLost,
  profileSwitched,
  vpnStarted,
  setLostDuringReview,
}

void main() {
  final sample = File('../docs/examples/routing/games-proxy-ru-direct.json')
      .readAsStringSync();

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<_Client> pick(
    WidgetTester tester,
    String text, {
    Set<String> installed = const {},
    bool retry = false,
    Future<void>? catalogRead,
  }) async {
    final requests = <String>[];
    final client = _Client(
      request: (method, body) async {
        expect(method, 'geodata');
        if (body != null) {
          expect(retry, isTrue);
          expect(installed.add(body['id'] as String), isTrue);
        }
        requests.add('$method $body');
        if (catalogRead != null && requests.length == 2) await catalogRead;
        return {
          'entries': [
            for (final id in [
              'geoip:ru',
              'geosite:steam',
              'geosite:epicgames',
              'geoip:de',
              if (retry) ...[
                'geosite:riot',
                'geosite:xbox',
                'geosite:playstation',
              ],
            ])
              {
                'id': id,
                'count': 1,
                'size': 100,
                'sha256': 'a' * 64,
                'version': 'b' * 40,
                'installed': installed.contains(id),
              },
          ],
        };
      },
    )..state = 'disconnected';
    final before = jsonEncode(client.settings);
    addTearDown(client.dispose);
    addTearDown(() {
      expect(requests, isNotEmpty);
      if (retry) return;
      expect(requests, everyElement('geodata null'));
      expect(client.saves, 0);
      if (catalogRead == null) expect(jsonEncode(client.settings), before);
    });
    const picker = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(picker, (call) async {
      expect(call.method, 'pickGeo');
      return utf8.encode(text);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    tester.view.physicalSize = retry
        ? const Size(360, 640)
        : const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(tester, find.byTooltip('Действия с профилем'));
    await tap(tester, find.text('Импорт из файла'));
    expect(find.text('Имя нового профиля'), findsNothing);
    return client;
  }

  testWidgets('Android offers the missing catalog entries without installing', (
    tester,
  ) async {
    await pick(tester, sample);
    for (final label in [
      'GeoIP · ru',
      'GeoSite · steam',
      'GeoSite · epicgames',
    ]) {
      expect(find.textContaining(label), findsOneWidget);
    }
    expect(find.textContaining('GeoIP · de'), findsNothing);
    expect(find.textContaining('Активный профиль не изменён'), findsOneWidget);
    expect(find.textContaining('Импорт геобаз из файла'), findsOneWidget);
    await tap(tester, find.text('Открыть геобазы'));
    expect(find.byTooltip('Импорт геобаз из файла'), findsOneWidget);
  });

  testWidgets('retry five games import after confirmed installation', (
    tester,
  ) async {
    final text = File(
      '../docs/examples/routing/five-games-proxy-ru-direct.json',
    ).readAsStringSync();
    final profile = jsonDecode(text) as Map;
    final installed = <String>{};
    final client = await pick(tester, text, retry: true, installed: installed);
    final original = client.settings['routeProfile'];
    await tap(tester, find.text('Открыть геобазы'));
    await tap(tester, find.text('Выбрать для импорта (6)'));
    await tap(tester, find.text('Скачать выбранные (6)'));
    expect(installed, isEmpty);
    await tap(tester, find.text('Скачать наборы'));
    expect(installed, hasLength(6));
    expect(installed, isNot(contains('geoip:de')));
    expect(find.text('Продолжить импорт профиля'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Имя нового профиля'), findsNothing);
    expect(client.settings['routeProfile'], original);
    await tap(tester, find.byTooltip('Действия с профилем'));
    await tap(tester, find.text('Импорт из файла'));
    await tap(tester, find.text('Сохранить'));
    expect(client.settings['routeProfile'], original);
    await tap(tester, find.textContaining('Выбор профиля ·'));
    await tap(tester, find.text(profile['name']));
    await tap(tester, find.text('Выбрать профиль'));
    expect(client.settings['routeProfile'], profile['name']);
    expect(client.settings['rules'], profile['rules']);
  });

  for (final change in _Change.values) {
    testWidgets('delayed catalog cannot commit import after ${change.name}', (
      tester,
    ) async {
      final read = Completer<void>();
      final installed = {'geoip:ru', 'geosite:steam'};
      final client = await pick(
        tester,
        sample,
        installed: installed,
        catalogRead: read.future,
      );
      final resume = find.text('Продолжить импорт профиля');
      await tester.ensureVisible(find.text('Открыть геобазы'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Открыть геобазы'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byTooltip('Обновить список'), findsOneWidget);
      expect(resume, findsNothing);

      switch (change) {
        case _Change.catalogClosed:
          await tester.pageBack();
          await tester.pumpAndSettle();
          expect(find.byTooltip('Обновить список'), findsNothing);
        case _Change.installedSetLost:
          installed.remove('geoip:ru');
        case _Change.profileSwitched:
          client.changeProfile();
        case _Change.vpnStarted:
          client.state = 'running';
        case _Change.setLostDuringReview:
          break;
      }
      final before = jsonEncode(client.settings);
      installed.add('geosite:epicgames');
      read.complete();
      await tester.pumpAndSettle();
      expect(client.routeCatalog['geosite'], contains('epicgames'));
      expect(find.text('Имя нового профиля'), findsNothing);
      if (change == _Change.catalogClosed || change == _Change.vpnStarted) {
        expect(resume, findsNothing);
      } else if (change == _Change.installedSetLost) {
        expect(resume, findsNothing);
        expect(find.text('Выбрать для импорта (1)'), findsOneWidget);
        installed.add('geoip:ru');
        await tap(tester, find.byTooltip('Обновить список'));
        await tap(tester, resume);
        expect(find.text('Имя нового профиля'), findsOneWidget);
        await tap(tester, find.text('Отмена'));
      } else {
        await tap(tester, resume);
        if (change == _Change.setLostDuringReview) {
          expect(find.text('Имя нового профиля'), findsOneWidget);
          installed.remove('geoip:ru');
          await client.refreshRouteCatalog();
          await tap(tester, find.text('Сохранить'));
        } else if (change == _Change.profileSwitched) {
          expect(
            find.textContaining('Настройки изменились'),
            findsOneWidget,
          );
        }
        expect(find.text('Имя нового профиля'), findsNothing);
      }
      expect(jsonEncode(client.settings), before);
    });
  }

  testWidgets('installed dependencies are omitted and cancel is safe', (
    tester,
  ) async {
    await pick(tester, sample, installed: {'geosite:steam', 'geoip:ru'});
    expect(find.textContaining('GeoSite · epicgames'), findsOneWidget);
    expect(find.textContaining('GeoSite · steam'), findsNothing);
    expect(find.textContaining('GeoIP · ru'), findsNothing);
    await tap(tester, find.text('Отмена'));
    expect(find.byTooltip('Действия с профилем'), findsOneWidget);
  });

  testWidgets('duplicate keys do not prompt installation', (tester) async {
    await pick(tester, sample.replaceFirst('"rules"', '"rules": [], "rules"'));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('Открыть геобазы'), findsNothing);
  });

  testWidgets('unknown IDs stay private', (tester) async {
    await pick(tester, sample.replaceFirst('epicgames', 'private-id'));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining('private-id'), findsNothing);
    expect(find.text('Открыть геобазы'), findsNothing);
  });
}
