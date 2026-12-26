import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

Future<void> openCatalog(
  WidgetTester tester,
  Size size,
  List<String> ids,
) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = 1.5;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final client = VelumClient.android(
    directory: Directory('unused'),
    request: (_, _) async => {
      'entries': [
        for (final id in ids)
          {
            'id': id,
            'installed': true,
            'size': 100,
            'count': 5,
            'sha256': 'a' * 64,
            'version': 'b' * 40,
          },
      ],
    },
  );
  addTearDown(client.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: arenaTheme(Brightness.dark),
      home: RouteCatalogPage(client: client),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  const ids = ['geoip:ru', 'geosite:steam'];
  for (final empty in [true, false]) {
    testWidgets(
      'phone shows offline import with ${empty ? "empty" : "installed"} catalog',
      (tester) async {
        const channel = MethodChannel('app.velum/vpn');
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        await openCatalog(tester, const Size(320, 568), empty ? [] : ids);
        final button = find.text('Импорт из файла');
        expect(button.hitTestable(), findsOneWidget);
        expect(
          find.textContaining('проверенного пакета').hitTestable(),
          findsOneWidget,
        );
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(calls, ['pickGeo']);
        if (empty) {
          expect(
            find.text('Нет доступных наборов. Обновите список.'),
            findsOneWidget,
          );
          await tester.tap(find.text('Обновления и хранение'));
          await tester.pumpAndSettle();
          expect(find.text('Автообновление геобаз'), findsOneWidget);
          return;
        }
        final search = find.byType(TextField);
        await tester.ensureVisible(search);
        await tester.pumpAndSettle();
        await tester.enterText(search, 'steam');
        await tester.pumpAndSettle();
        final card = find.text('GeoSite · steam');
        await tester.ensureVisible(card);
        await tester.pumpAndSettle();
        expect(card.hitTestable(), findsOneWidget);
        expect(find.text('GeoIP · ru'), findsNothing);
      },
    );
  }

  testWidgets('wide layout keeps the toolbar import action', (tester) async {
    await openCatalog(tester, const Size(1024, 800), ids);
    expect(find.text('Импорт из файла'), findsNothing);
    expect(find.text('Автообновление геобаз').hitTestable(), findsOneWidget);
    expect(
      find.byTooltip('Импорт геобаз из файла').hitTestable(),
      findsOneWidget,
    );
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
  });
}
