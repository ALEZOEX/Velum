import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_backup.dart';
import 'package:velum/mobile_settings.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) async => throw StateError('Unexpected request'),
      ) {
    state = 'disconnected';
  }

  final restores = <String>[];
  bool fail = false;
  Completer<void>? barrier;

  @override
  Future<void> restoreBackup(String source) async {
    restores.add(source);
    if (fail) throw const FormatException('private-detail');
    await barrier?.future;
  }

  void update() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/vpn');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const source = '{"format":"velum-backup","version":2,"profiles":[]}';
  final pick = find.text('Восстановить из файла');
  final confirm = find.text('Восстановить');
  final title = find.text('Восстановить данные?');
  late _Client client;
  late Future<Uint8List?> Function() read;
  late List<String> calls;

  setUp(() {
    client = _Client();
    calls = [];
    read = () async => utf8.encode(source);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return read();
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    client.dispose();
  });

  Future<void> start(WidgetTester t) async {
    await t.pumpWidget(MaterialApp(home: MobileBackup(client: client)));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets('Settings restore requires confirmation and submits once', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: MobileSettings(client: client)),
      ),
    );
    await tap(t, find.text('Резервная копия'));
    expect(find.byType(MobileBackup), findsOneWidget);
    final chosen = Completer<Uint8List?>();
    read = () => chosen.future;
    await t.tap(pick);
    await t.tap(pick);
    expect(calls, ['pickProfiles']);
    chosen.complete(utf8.encode(source));
    await t.pumpAndSettle();
    expect(calls, ['pickProfiles']);
    expect(title, findsOneWidget);
    expect(find.textContaining('пароли'), findsOneWidget);
    expect(find.textContaining('Автоподключение выключится'), findsOneWidget);
    expect(find.textContaining('прямые исключения из копии'), findsOneWidget);
    await tap(t, find.text('Отмена'));
    expect(client.restores, isEmpty);
    await tap(t, pick);
    client.barrier = Completer<void>();
    await tap(t, confirm);
    expect(client.restores, [source]);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    client.barrier!.complete();
    await t.pumpAndSettle();
    expect(find.text('Резервная копия восстановлена'), findsOneWidget);
  });

  testWidgets(
    'Busy and VPN states block picking and are rechecked on confirmation',
    (t) async {
      client.busy = true;
      await start(t);
      expect(find.text('Дождитесь завершения операции.'), findsOneWidget);
      await tap(t, pick);
      client
        ..busy = false
        ..state = 'running'
        ..update();
      await t.pumpAndSettle();
      expect(find.text('Сначала отключите VPN.'), findsOneWidget);
      await tap(t, pick);
      expect(calls, isEmpty);
      client
        ..state = 'disconnected'
        ..update();
      await t.pumpAndSettle();
      await tap(t, pick);
      client
        ..state = 'connecting'
        ..update();
      await tap(t, confirm);
      expect(client.restores, isEmpty);
      expect(find.text('Сначала отключите VPN.'), findsOneWidget);
    },
  );

  testWidgets(
    'Cancel, invalid bytes and provider errors never open the dialog',
    (t) async {
      await start(t);
      read = () async => null;
      await tap(t, pick);
      expect(title, findsNothing);
      for (final bytes in [
        Uint8List.fromList([0xff]),
        utf8.encode('{"format":"private-detail","profiles":[]}'),
        utf8.encode(source.padRight(4 * 1024 * 1024 + 1)),
      ]) {
        read = () async => bytes;
        await tap(t, pick);
        expect(title, findsNothing);
        expect(find.textContaining('private-detail'), findsNothing);
      }
      read = () async => throw PlatformException(code: 'private-detail');
      await tap(t, pick);
      expect(find.textContaining('private-detail'), findsNothing);
      expect(title, findsNothing);
      expect(client.restores, isEmpty);
    },
  );

  testWidgets('Client validation errors remain private', (t) async {
    client.fail = true;
    await start(t);
    await tap(t, pick);
    await tap(t, confirm);
    expect(find.textContaining('Не удалось восстановить'), findsOneWidget);
    expect(find.textContaining('private-detail'), findsNothing);
  });

  testWidgets('Late picker response cannot restore after disposal', (t) async {
    final result = Completer<Uint8List?>();
    read = () => result.future;
    await start(t);
    await t.tap(pick);
    await t.pumpWidget(const SizedBox.shrink());
    result.complete(utf8.encode(source));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(client.restores, isEmpty);
  });
}
