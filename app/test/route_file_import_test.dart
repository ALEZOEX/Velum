import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/client.dart';
import 'package:velum/geo_file_picker.dart';
import 'package:velum/route_rules.dart';

import 'incy_clipboard_fixture.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) async => throw StateError('Unexpected command'),
      );

  @override
  RouteCatalog routeCatalog = {
    'geoip': {'ru'},
  };

  @override
  Future<void> refreshRouteCatalog({String? install}) async {}

  int saves = 0;
  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    saves++;
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const android = MethodChannel('app.velum/vpn');
  const desktop = MethodChannel('plugins.flutter.io/file_selector');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final sample = File('../docs/examples/routing/ru-direct.json');
  final bytes = sample.readAsBytesSync();
  const limit = 1024 * 1024;

  tearDown(() {
    messenger.setMockMethodCallHandler(android, null);
    messenger.setMockMethodCallHandler(desktop, null);
  });

  test(
    'desktop reads a local JSON profile and enforces the route limit',
    () async {
      var path = sample.resolveSymbolicLinksSync();
      messenger.setMockMethodCallHandler(desktop, (call) async => [path]);
      expect(await pickRoutingProfileFile(android: false), utf8.decode(bytes));
      final dir = Directory.systemTemp.createTempSync('private-picker-');
      addTearDown(() => dir.deleteSync(recursive: true));
      path = '${dir.path}/private.json';
      File(path).writeAsBytesSync(Uint8List(limit + 1)..setAll(0, bytes));
      await expectLater(
        pickRoutingProfileFile(android: false),
        throwsFormatException,
      );
    },
  );

  test(
    'Android rejects oversized files, malformed UTF-8 and links privately',
    () async {
      Uint8List? data;
      messenger.setMockMethodCallHandler(android, (call) async => data);
      expect(await pickRoutingProfileFile(android: true), isNull);
      data = Uint8List(limit)
        ..fillRange(0, limit, 32)
        ..setAll(0, bytes);
      expect(
        (await pickRoutingProfileFile(android: true))!.trim(),
        utf8.decode(bytes).trim(),
      );
      for (data in [
        Uint8List(limit + 1)..setAll(0, bytes),
        Uint8List.fromList([...bytes, 255]),
        utf8.encode('happ://routing/add/private'),
      ]) {
        await expectLater(
          pickRoutingProfileFile(android: true),
          throwsFormatException,
        );
      }
    },
  );

  late _Client client;
  Future<void> mount(WidgetTester tester) async {
    client = _Client()..state = 'disconnected';
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(320, 568);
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
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> pick(WidgetTester tester) async {
    await tap(tester, find.byTooltip('Действия с профилем'));
    expect(find.text('Импорт JSON или ссылки'), findsOneWidget);
    await tap(tester, find.text('Импорт из файла'));
  }

  testWidgets(
    'file import keeps the active profile and checks the catalog again',
    (tester) async {
      await mount(tester);
      final original = {...client.settings};
      messenger.setMockMethodCallHandler(android, (call) async {
        expect(call.method, 'pickGeo');
        return bytes;
      });
      await pick(tester);
      expect(find.text('Имя нового профиля'), findsOneWidget);
      expect(find.text('GeoIP RU напрямую'), findsOneWidget);
      expect(client.saves, 0);
      client.routeCatalog = {};
      await tap(tester, find.text('Сохранить'));
      expect(client.saves, 0);
      await pick(tester);
      expect(find.text('Имя нового профиля'), findsNothing);
      client.routeCatalog = {
        'geoip': {'ru'},
      };
      await pick(tester);
      await tap(tester, find.text('Сохранить'));
      expect(client.saves, 1);
      expect(client.settings, {
        ...original,
        'routeProfiles': [jsonDecode(utf8.decode(bytes))..remove('format')],
      });
    },
  );

  testWidgets('external JSON requires review before the name dialog', (
    tester,
  ) async {
    await mount(tester);
    messenger.setMockMethodCallHandler(
      android,
      (_) async => utf8.encode(jsonEncode(incyClipboardFixture)),
    );
    await pick(tester);
    expect(find.text('Имя нового профиля'), findsNothing);
    await tap(tester, find.text('Отмена'));
    expect(client.saves, 0);
    await pick(tester);
    await tap(tester, find.text('Перенести только правила'));
    expect(find.text('Имя нового профиля'), findsOneWidget);
    await tap(tester, find.text('Отмена'));
    expect(client.saves, 0);
  });

  testWidgets('cancellation is silent and provider errors stay private', (
    tester,
  ) async {
    await mount(tester);
    messenger.setMockMethodCallHandler(android, (_) async => null);
    await pick(tester);
    expect(find.byType(SnackBar), findsNothing);
    messenger.setMockMethodCallHandler(android, (_) async {
      throw PlatformException(code: 'read', message: '/private/data.json');
    });
    await pick(tester);
    expect(find.textContaining('1 МиБ'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(client.saves, 0);
  });

  testWidgets('only one picker runs and stale results are ignored', (
    tester,
  ) async {
    await mount(tester);
    final pending = Completer<Uint8List>();
    var calls = 0;
    messenger.setMockMethodCallHandler(android, (_) async {
      calls++;
      return pending.future;
    });
    await pick(tester);
    final preset = find.widgetWithText(ListTile, 'Готовые режимы');
    expect(tester.widget<ListTile>(preset).enabled, isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.byType(PopupMenuButton<String>).first);
    await tester.pumpAndSettle();
    expect(find.text('Импорт из файла'), findsNothing);
    expect(calls, 1);
    client.settings = {...client.settings};
    pending.complete(bytes);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(preset).enabled, isTrue);
    expect(find.text('Имя нового профиля'), findsNothing);
    expect(client.saves, 0);
  });
}
