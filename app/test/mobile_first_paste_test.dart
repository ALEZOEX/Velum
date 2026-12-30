import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await (FontLoader('ArenaSans')
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Regular.ttf'))
          ..addFont(rootBundle.load('assets/fonts/NotoSans-Bold.ttf')))
        .load();
  });
  testWidgets(
    'First paste is reachable without scrolling on small Android phones with large text',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 48);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      )..state = 'disconnected';
      addTearDown(client.dispose);
      const link = 'https://example.invalid/provider';
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': link};
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(MobileApp(client: client));
      await tester.pumpAndSettle();
      final paste = find.byKey(const ValueKey('empty-paste'));
      expect(paste.hitTestable(), findsOneWidget);
      expect(
        tester.getRect(paste).bottom,
        lessThan(tester.getRect(find.byType(NavigationBar)).top),
      );
      await tester.tap(paste);
      await tester.pumpAndSettle();
      expect(find.text(link), findsNothing);
      expect(find.text('Добавить провайдера'), findsOneWidget);
    },
  );
}
