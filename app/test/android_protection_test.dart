import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_protection.dart';
import 'package:velum/client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/vpn');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const protected = {'supported': true, 'alwaysOn': true, 'lockdown': true};
  const automatic = {'supported': true, 'alwaysOn': true, 'lockdown': false};
  const manual = {'supported': true, 'alwaysOn': false, 'lockdown': false};

  late VelumClient client;
  late Future<Object?> Function() read;
  final calls = <String>[];
  bool failOpen = false;

  setUp(() {
    calls.clear();
    failOpen = false;
    read = () async => protected;
    client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async => throw StateError('Unexpected $method'),
    )..state = 'running';
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      expect(call.arguments, isNull);
      if (call.method == 'protection') return read();
      expect(call.method, 'openVpnSettings');
      if (failOpen) {
        throw PlatformException(code: 'unavailable', message: 'private');
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    client.dispose();
  });

  Future<void> mount(WidgetTester t, {double scale = 1}) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: AndroidProtection(client: client)),
        ),
      ),
    );
    await t.pump();
  }

  testWidgets('offline recovery help is local and follows the launch setting', (
    t,
  ) async {
    client.state = 'disconnected';
    await mount(t, scale: 1.8);
    final title = find.text('Если VPN не восстановился');
    await t.ensureVisible(title);
    await t.pumpAndSettle();
    expect(
      t
          .getSize(find.ancestor(of: title, matching: find.byType(ListTile)))
          .height,
      greaterThanOrEqualTo(48),
    );
    expect(find.textContaining('При повторном сбое'), findsNothing);
    await t.tap(title);
    await t.pumpAndSettle();
    expect(find.textContaining('При повторном сбое'), findsOneWidget);
    expect(find.textContaining('Автоподключение выключено'), findsOneWidget);
    client.settings = {...client.settings, 'autoConnect': true};
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.textContaining('Автоподключение выключено'), findsNothing);
    expect(find.textContaining('При запуске Velum попробует'), findsOneWidget);
    expect(find.textContaining('При возврате из фона'), findsOneWidget);
    final warning = find.textContaining('Оставьте блокировку');
    await t.ensureVisible(warning);
    await t.pumpAndSettle();
    expect(warning, findsOneWidget);
    await t.ensureVisible(title);
    await t.pumpAndSettle();
    await t.tap(title);
    await t.pumpAndSettle();
    expect(warning, findsNothing);
    expect(calls, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('No query or positive guarantee until a session is running', (
    t,
  ) async {
    client.state = 'disconnected';
    await mount(t);
    expect(find.textContaining('подключите VPN Velum'), findsOneWidget);
    expect(calls, isEmpty);
    await t.tap(find.text('Настройки VPN в Android'));
    await t.pumpAndSettle();
    expect(calls, ['openVpnSettings']);
    client
      ..state = 'running'
      ..notifyListeners();
    await t.pumpAndSettle();
    expect(calls, ['openVpnSettings', 'protection']);
    expect(find.text('Постоянный VPN · включён'), findsOneWidget);
    expect(find.text('Блокировка без VPN · включена'), findsOneWidget);
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(calls, ['openVpnSettings', 'protection']);
  });

  testWidgets(
    'Always-on does not imply lockdown, return from Android reads policy again',
    (t) async {
      read = () async => automatic;
      await mount(t, scale: 2);
      await t.pumpAndSettle();
      expect(find.text('Постоянный VPN · включён'), findsOneWidget);
      expect(find.text('Блокировка без VPN · выключена'), findsOneWidget);
      final settings = find.text('Настройки VPN в Android');
      await t.ensureVisible(settings);
      await t.tap(settings);
      await t.pumpAndSettle();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      read = () async => manual;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(calls, ['protection', 'openVpnSettings', 'protection']);
      expect(find.text('Постоянный VPN · выключен'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Old session answer is discarded and a malformed reply stays unknown',
    (t) async {
      final old = Completer<Object?>();
      read = () => old.future;
      await mount(t);
      read = () async => {
        'supported': true,
        'alwaysOn': true,
        'lockdown': 'private',
      };
      client
        ..status = {'activeProfile': 'new'}
        ..notifyListeners();
      await t.pumpAndSettle();
      old.complete(protected);
      await t.pumpAndSettle();
      expect(find.textContaining('Не удалось узнать статус'), findsOneWidget);
      expect(find.textContaining('включена'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      read = () async => protected;
      await t.tap(find.byTooltip('Обновить статус защиты'));
      await t.pumpAndSettle();
      expect(find.text('Блокировка без VPN · включена'), findsOneWidget);
      client
        ..busy = true
        ..notifyListeners();
      await t.pumpAndSettle();
      expect(find.textContaining('включена'), findsNothing);
    },
  );

  testWidgets(
    'Unavailable OS API and missing settings activity do not claim a policy',
    (t) async {
      read = () async => {'supported': false};
      failOpen = true;
      await mount(t);
      await t.pumpAndSettle();
      expect(
        find.textContaining('только в системных настройках'),
        findsOneWidget,
      );
      expect(find.textContaining('Блокировка без VPN'), findsNothing);
      await t.tap(find.text('Настройки VPN в Android'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('Не удалось открыть настройки'),
        findsOneWidget,
      );
      expect(find.textContaining('private'), findsNothing);
    },
  );

  testWidgets('A timeout does not leave a stale protection outcome', (t) async {
    await mount(t);
    await t.pumpAndSettle();
    final pending = Completer<Object?>();
    read = () => pending.future;
    await t.tap(find.byTooltip('Обновить статус защиты'));
    await t.pump();
    expect(find.textContaining('включена'), findsNothing);
    await t.pump(const Duration(seconds: 6));
    await t.pumpAndSettle();
    pending.complete(protected);
    await t.pumpAndSettle();
    expect(find.textContaining('Не удалось узнать статус'), findsOneWidget);
    expect(find.textContaining('включена'), findsNothing);
  });
}
