import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_routing.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

class _Client extends VelumClient {
  _Client({required super.request})
    : super.android(directory: Directory('unused'));

  int saves = 0;
  RoutingProfiles get savedRoutes =>
      RoutingProfiles.read(settings, android: true);

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    saves++;
    settings = {...settings, ...value};
    notifyListeners();
  }
}

void main() {
  final example = jsonDecode(
    File('../docs/examples/routing/five-games-proxy-ru-direct.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  const original = RouteProfile('Исходный', 'rules', [
    {'type': 'domain', 'value': 'example.test', 'action': 'block'},
  ]);

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label);
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target.hitTestable());
    await tester.pumpAndSettle();
  }

  Future<_Client> open(
    WidgetTester tester, {
    required bool installed,
    Completer<void>? verification,
  }) async {
    final unexpected = <String>[];
    var reads = 0;
    final client = _Client(
      request: (method, body) async {
        if (method != 'geodata' || body != null) unexpected.add(method);
        if (++reads == 2 && verification != null) await verification.future;
        return {
          'entries': [
            for (final rule in example['rules'] as List)
              {
                'id': "${rule['type']}:${rule['value']}",
                'count': 1,
                'size': 100,
                'sha256': 'a' * 64,
                'version': 'b' * 40,
                'installed': installed,
              },
          ],
        };
      },
    )..state = 'disconnected';
    addTearDown(client.dispose);
    client.settings.addAll(const RoutingProfiles(original, []).patch());
    final before = jsonEncode(client.settings);

    const channel = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      unexpected.add(call.method);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    addTearDown(() => expect(unexpected, isEmpty));
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ArenaRouting(client: client, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tap(tester, 'Готовые режимы');
    const title = 'Пять игровых сервисов через VPN';
    final list = find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(find.text(title), 220, scrollable: list);
    if (verification == null) {
      await tap(tester, title);
    } else {
      await tester.ensureVisible(find.text(title));
      await tester.pumpAndSettle();
      await tester.tap(find.text(title).hitTestable());
      await tester.pump();
      expect(reads, 2);
    }
    expect(client.saves, 0);
    expect(jsonEncode(client.settings), before);
    return client;
  }

  testWidgets('a delayed Geo check cannot act on newer settings', (
    tester,
  ) async {
    final pending = Completer<void>();
    final client = await open(tester, installed: true, verification: pending);
    final presets = find.widgetWithText(ListTile, 'Готовые режимы');
    expect(tester.widget<ListTile>(presets).enabled, isFalse);
    expect(
      find.descendant(
        of: presets,
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );
    client.settings = {...client.settings};
    pending.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(presets).enabled, isTrue);
    expect(find.text('Имя нового профиля'), findsNothing);
    expect(client.saves, 0);
  });

  testWidgets(
    'missing datasets can be dismissed without downloading or saving',
    (tester) async {
      final client = await open(tester, installed: false);
      final before = jsonEncode(client.settings);
      expect(find.text('Нужны геобазы'), findsOneWidget);
      expect(find.text('Имя нового профиля'), findsNothing);
      await tap(tester, 'Отмена');
      expect(find.text('Нужны геобазы'), findsNothing);
      expect(find.text('Готовые режимы'), findsOneWidget);
      expect(jsonEncode(client.settings), before);
      expect(client.saves, 0);
    },
  );

  testWidgets(
    'five games preset stays inactive until direct access is confirmed',
    (tester) async {
      final client = await open(tester, installed: true);
      expect(find.text('Имя нового профиля'), findsOneWidget);
      await tap(tester, 'Сохранить');
      expect(client.saves, 1);
      expect(client.savedRoutes.active.toJson(), original.toJson());
      expect(jsonDecode(client.savedRoutes.others.single.export()), example);

      await tap(tester, 'Выбор профиля · 2');
      await tap(tester, example['name'] as String);
      expect(find.text('Разрешить прямой выход?'), findsOneWidget);
      expect(client.saves, 1);
      expect(client.savedRoutes.active.toJson(), original.toJson());
      await tap(tester, 'Выбрать профиль');
      expect(client.saves, 2);
      expect(jsonDecode(client.savedRoutes.active.export()), example);
      expect(client.savedRoutes.others.single.toJson(), original.toJson());
    },
  );
}
