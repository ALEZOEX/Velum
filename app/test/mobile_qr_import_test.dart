import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_qr_import.dart';

class _Client extends Fake implements VelumClient {
  @override
  final subscriptions = <Subscription>[];
  @override
  bool get androidVpn => true;
  final imports = <String>[];
  bool fail = false;
  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports.add(text);
    if (fail) throw FormatException('sensitive: $text');
  }
}

void main() {
  const channel = MethodChannel('app.velum/vpn');
  const profile = 'trojan://synthetic-secret@192.0.2.1:443#hidden-name';
  const subscription =
      'https://sub.example.org/hidden-path?token=synthetic-secret';
  late _Client client;
  late Future<String?> Function() select;
  late int calls;
  late bool camera;
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    calls = 0;
    camera = false;
    client = _Client();
    select = () async => profile;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, camera ? 'scanQr' : 'pickQr');
      expect(call.arguments, isNull);
      calls++;
      return select();
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('accepts one server or an unambiguous HTTPS subscription', () {
    expect(describeMobileQr(profile).protocol, 'TROJAN');
    expect(describeMobileQr(subscription).subscriptionHost, 'sub.example.org');
    expect(
      describeMobileQr('https://foo.example:8443/path').subscriptionHost,
      'foo.example:8443',
    );
    expect(describeMobileQr('socks5://[2001:db8::1]:1080').protocol, 'SOCKS5');
  });

  test('rejects credentials in web links and unsafe or ambiguous data', () {
    for (final value in [
      '',
      'https://user:pass@sub.example/path',
      'https://@sub.example/test',
      'https://sub.example:444#proxy',
      'https://sub.example:65536/x',
      'https://sub.example%40bad.example/',
      'https://sub.example\\@bad.example/x',
      'https://127.0.0.1/x',
      'https://[::1]/x',
      'https://test.local/x',
      'https://foo..example/x',
      'https://test.example/path%0a',
      'http://sub.example/download',
      'http://user:pass@sub.example:8123',
      'velum://add/https%3A%2F%2Fexample.org',
      'file:///tmp/x',
      'WIFI:T:WPA;S:synthetic;P:synthetic;;',
      ' $profile',
      '$profile\n$subscription',
      '$profile\u202ewrong',
      '$profile\u0000',
      '$profile${'x' * 2953}',
      '$profile${'э' * 1500}',
    ]) {
      expect(
        () => describeMobileQr(value),
        throwsA(
          isA<FormatException>().having((e) => e.source, 'source', isNull),
        ),
      );
    }
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showArenaImport(context, client),
              child: const Text('Открыть'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Открыть'));
    await tester.pumpAndSettle();
    if (camera) {
      final scan = find.text('Сканировать камерой');
      await tester.ensureVisible(scan);
      await tester.pumpAndSettle();
      await tester.tap(scan);
      await tester.pumpAndSettle();
    } else {
      await pick(tester);
    }
  }

  void expectPrivate() {
    for (final value in [
      'synthetic-secret',
      'hidden-name',
      'hidden-path',
      'sensitive:',
    ]) {
      expect(
        find.textContaining(value, findRichText: true, skipOffstage: false),
        findsNothing,
      );
    }
  }

  testWidgets('camera uses the same private confirmation before saving', (
    tester,
  ) async {
    camera = true;
    await open(tester);
    expectPrivate();
    expect(calls, 1);
    expect(client.imports, isEmpty);
    await tester.tap(find.text('Добавить').last);
    await tester.pumpAndSettle();
    expect(client.imports, [profile]);
  });

  testWidgets('camera denial keeps the image importer accessible', (
    tester,
  ) async {
    camera = true;
    select = () async =>
        throw PlatformException(code: 'camera_unavailable', message: profile);
    await open(tester);
    expectPrivate();
    expect(client.imports, isEmpty);
    expect(find.textContaining('Камера недоступна'), findsOneWidget);
    expect(find.text('QR из файла'), findsOneWidget);
  });

  testWidgets('a profile is saved only after confirmation and never pasted', (
    tester,
  ) async {
    await open(tester);
    expect(calls, 1);
    expect(client.imports, isEmpty);
    expect(find.text('Добавить сервер?'), findsOneWidget);
    expectPrivate();
    await tester.tap(find.widgetWithText(FilledButton, 'Добавить'));
    await tester.pumpAndSettle();
    expect(client.imports, [profile]);
    expect(find.byType(ArenaImport), findsNothing);
  });

  testWidgets(
    'subscription exposes only the domain and requires separate consent',
    (tester) async {
      select = () async => subscription;
      await open(tester);
      expect(client.imports, isEmpty);
      expect(find.textContaining('sub.example.org'), findsOneWidget);
      expectPrivate();
      await tester.tap(find.text('Отмена').last);
      await tester.pumpAndSettle();
      expect(client.imports, isEmpty);
      await pick(tester);
      expect(client.imports, isEmpty);
      await tester.tap(find.widgetWithText(FilledButton, 'Загрузить'));
      await tester.pumpAndSettle();
      expect(client.imports, [subscription]);
    },
  );

  testWidgets(
    'cancel and platform errors keep the draft and never echo secrets',
    (tester) async {
      select = () async => null;
      await open(tester);
      final input = find.byKey(const ValueKey('arena-import-input'));
      await tester.enterText(input, 'draft');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      select = () async =>
          throw PlatformException(code: 'qr_invalid', message: profile);
      await pick(tester);
      expect(
        find.textContaining('Не удалось прочитать QR-код'),
        findsOneWidget,
      );
      expect(find.text('draft'), findsOneWidget);
      expectPrivate();
      select = () async => profile;
      client.fail = true;
      await pick(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Добавить'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Не удалось сохранить сервер'),
        findsOneWidget,
      );
      expectPrivate();
    },
  );

  testWidgets('image failure explains limits and permits a camera retry', (
    tester,
  ) async {
    select = () async =>
        throw PlatformException(code: 'qr_invalid', message: subscription);
    await open(tester);
    expectPrivate();
    expect(find.textContaining('8 МиБ'), findsOneWidget);
    expect(find.textContaining('4096'), findsOneWidget);
    expect(find.textContaining('8 388 608'), findsOneWidget);
    expect(client.imports, isEmpty);

    camera = true;
    const link = '$subscription%2Fpart%3D&key=a+b';
    select = () async => link;
    final scan = find.text('Сканировать камерой');
    await tester.ensureVisible(scan);
    await tester.pumpAndSettle();
    await tester.tap(scan);
    await tester.pumpAndSettle();
    expect(calls, 2);
    expectPrivate();
    expect(find.textContaining('Не удалось прочитать QR-код'), findsNothing);
    expect(client.imports, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, 'Загрузить'));
    await tester.pumpAndSettle();
    expect(client.imports, [link]);
  });

  testWidgets('late completion after dialog dismissal cannot import', (
    tester,
  ) async {
    final result = Completer<String?>();
    select = () => result.future;
    await open(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    result.complete(profile);
    await tester.pumpAndSettle();
    expect(find.byType(ArenaImport), findsNothing);
    expect(client.imports, isEmpty);
    expect(tester.takeException(), isNull);
  });
}

Future<void> pick(WidgetTester tester) async {
  final action = find.text('QR из файла');
  await tester.ensureVisible(action);
  await tester.pumpAndSettle();
  await tester.tap(action);
  await tester.pumpAndSettle();
}
