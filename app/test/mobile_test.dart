import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late VelumClient client;
  final calls = <String>[];
  late Completer<Map<String, dynamic>> connected;
  const power = ValueKey('arena-power');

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

  void prepare() {
    directory = Directory.systemTemp.createTempSync('velum-mobile-');
    calls.clear();
    connected = Completer();
    client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        calls.add(method);
        if (method == 'connect') return connected.future;
        if (method == 'logs') {
          return {
            'entries': [
              {'level': 'INFO', 'message': 'Example'},
            ],
          };
        }
        return {'state': 'disconnected'};
      },
    )..state = 'disconnected';
    client.profiles.add(parseProfile('trojan://fake@192.0.2.1:443#Хельсинки'));
    addTearDown(() async {
      client.dispose();
      await directory.delete(recursive: true);
    });
  }

  Future<void> mount(WidgetTester tester, Size size, {double scale = 1}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('mobile-view'),
        child: MobileApp(client: client),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tab(WidgetTester tester, int index) async {
    await tester.tap(find.byType(NavigationDestination).at(index));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'double tap while awaiting Android consent sends only one command',
    (tester) async {
      prepare();
      await mount(tester, const Size(360, 800));
      await tester.tap(find.byKey(power));
      await tester.pump();
      await tester.tap(find.byKey(power));
      await tester.pump();
      expect(calls, ['connect']);
      connected.complete({
        'state': 'running',
        'mode': 'tun',
        'verified': false,
      });
      await tester.pumpAndSettle();
      expect(calls, ['connect']);
      expect(find.text('Туннель запущен'), findsOneWidget);
      expect(find.text('Доступ в интернет не проверен'), findsOneWidget);
      expect(find.text('Соединение проверено'), findsNothing);
      await tester.tap(find.byKey(power));
      await tester.pumpAndSettle();
      expect(calls, ['connect', 'disconnect']);
      expect(find.text('VPN выключен'), findsOneWidget);
    },
  );

  testWidgets('Android tap targets and accessibility labels', (tester) async {
    prepare();
    await mount(tester, const Size(390, 844));
    for (final page in [0, 1, 2, 3]) {
      await tab(tester, page);
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    }
  });

  testWidgets(
    'search keeps focus and filters when the keyboard resizes the window',
    (tester) async {
      prepare();
      client.profiles.add(parseProfile('trojan://fake@192.0.2.2:443#Берлин'));
      await mount(tester, const Size(320, 568));
      await tab(tester, 1);
      final search = find.byType(TextField);
      await tester.enterText(search, 'Берлин');
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(find.text('Хельсинки'), findsNothing);
      expect(find.text('Берлин'), findsWidgets);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(find.text('Хельсинки'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'empty state opens import and omits desktop-only QR and tray options',
    (tester) async {
      prepare();
      client.profiles.clear();
      await mount(tester, const Size(320, 568), scale: 2);
      await tester.tap(find.byKey(power));
      await tester.pumpAndSettle();
      expect(find.text('Сканировать'), findsNothing);
      expect(find.text('Вставить'), findsOneWidget);
      expect(find.text('Файл'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('arena-import-input')),
        'https://example.invalid/sub',
      );
      await tester.pumpAndSettle();
      expect(find.text('Добавить провайдера'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tab(tester, 3);
      expect(find.text('Системный прокси'), findsNothing);
      expect(tester.takeException(), isNull);
      expect(calls, isEmpty);
    },
  );

  for (final size in [
    const Size(320, 568),
    const Size(700, 320),
    const Size(1024, 1366),
  ]) {
    testWidgets('responsive layout and navigation at $size with large text', (
      tester,
    ) async {
      prepare();
      client.subscriptions.add(
        Subscription(
          id: 'provider',
          url: 'https://example.invalid/private',
          title: 'Длинное название ' * 6,
          upload: 2345678,
          download: 987123,
          total: 5671234567,
          lastUpdated: DateTime.utc(2025, 1, 12),
        ),
      );
      client.profiles.add(
        parseProfile(
          'trojan://fake@192.0.2.2:443#${'Длинное название сервера ' * 6}',
        ),
      );
      await mount(tester, size, scale: 2);
      for (final page in [1, 2, 3, 0]) {
        await tab(tester, page);
        expect(tester.takeException(), isNull, reason: 'page $page');
        for (final button in find.byType(NavigationDestination).evaluate()) {
          final target = tester.getSize(find.byWidget(button.widget));
          expect(target.shortestSide, greaterThanOrEqualTo(48));
        }
      }
      await tester.tap(find.byTooltip('Журнал VPN'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Example'), findsOneWidget);
      expect(calls, ['logs']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Velum Android active tunnel reference with bundled Noto fonts', (
    tester,
  ) async {
    prepare();
    client
      ..state = 'running'
      ..mode = 'tun'
      ..status = {'verified': false, 'uptimeSeconds': 3182};
    await mount(tester, const Size(390, 844));
    await expectLater(
      find.byKey(const ValueKey('mobile-view')),
      matchesGoldenFile('goldens/mobile-running.png'),
    );
  }, skip: !Platform.isLinux);
}
