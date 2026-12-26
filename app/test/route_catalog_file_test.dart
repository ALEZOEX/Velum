import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';
import 'package:velum/route_dataset.dart';

final bytes = utf8.encode('{"rules":[]}');
final digest = sha256.convert(bytes).toString();
final version = 'ab' * 20;

class _Catalog {
  final writes = <(String, Map<String, dynamic>)>[];
  int picks = 0;
  bool installed = false;
  Completer<void>? publish;
  Future<Uint8List?> Function() pick = () async => bytes;

  late final client = VelumClient.android(
    directory: Directory('unused'),
    request: (method, body) async {
      if (body != null) {
        writes.add((method, body));
        if (publish != null) await publish!.future;
        installed = true;
      }
      return {
        'entries': [
          {
            'id': 'geosite:category-ru',
            'count': 1,
            'size': bytes.length,
            'version': version,
            'sha256': digest,
            'installed': installed,
            if (installed) ...{
              'installedVersion': version,
              'installedSha256': digest,
            },
          },
        ],
      };
    },
  );

  Future<void> open(WidgetTester tester) async {
    addTearDown(client.dispose);
    const channel = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickGeo');
      picks++;
      return pick();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: RouteCatalogPage(client: client),
      ),
    );
    await tester.pumpAndSettle();
  }
}

Future<void> tap(
  WidgetTester tester,
  String label, {
  bool settle = true,
}) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  if (settle) await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'a narrow card copies the pinned URL and imports only on consent',
    (tester) async {
      final catalog = _Catalog();
      await catalog.open(tester);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tap(tester, 'Из файла');
      expect(find.textContaining('category-ru.json'), findsOneWidget);
      await tap(tester, 'Скопировать адрес файла');
      expect(
        copied,
        'https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/'
        '$version/geo/geosite/category-ru.json',
      );
      expect(find.text('Адрес скопирован'), findsOneWidget);
      await tap(tester, 'Отмена');
      expect(catalog.picks, 0);
      expect(catalog.writes, isEmpty);
      await tap(tester, 'Из файла');
      await tap(tester, 'Выбрать JSON');
      expect(catalog.picks, 1);
      expect(catalog.writes, hasLength(1));
      final (method, body) = catalog.writes.single;
      expect(method, 'geodata/import');
      expect(body, {'id': 'geosite:category-ru', 'data': base64Encode(bytes)});
      expect(find.text('Установлен и проверен'), findsOneWidget);
      expect(find.text('Из файла'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancel and wrong digest leave the card available for retry', (
    tester,
  ) async {
    final catalog = _Catalog()..pick = () async => null;
    await catalog.open(tester);
    await tap(tester, 'Из файла');
    await tap(tester, 'Выбрать JSON');
    expect(catalog.picks, 1);
    expect(find.byType(SnackBar), findsNothing);
    catalog.pick = () async => Uint8List(bytes.length);
    await tap(tester, 'Из файла');
    await tap(tester, 'Выбрать JSON');
    expect(catalog.writes, isEmpty);
    expect(find.textContaining(DatasetIssue.integrity.message), findsWidgets);
    expect(find.text('Из файла'), findsOneWidget);
    expect(find.text('Скачать'), findsOneWidget);
    expect(find.text('Установлен и проверен'), findsNothing);
  });

  testWidgets('a late import receipt is not shown on another client', (
    tester,
  ) async {
    final first = _Catalog()..publish = Completer<void>();
    final second = _Catalog();
    await first.open(tester);
    await tap(tester, 'Из файла');
    await tap(tester, 'Выбрать JSON', settle: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(first.writes, hasLength(1));
    final state = tester.state(find.byType(RouteCatalogPage));
    await second.client.refreshRouteCatalog();
    addTearDown(second.client.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: RouteCatalogPage(client: second.client),
      ),
    );
    expect(tester.state(find.byType(RouteCatalogPage)), same(state));
    first.publish!.complete();
    await tester.pumpAndSettle();
    expect(first.installed, isTrue);
    expect(second.installed, isFalse);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Установлен и проверен'), findsNothing);
  });

  testWidgets('an inventory refresh during picking invalidates consent', (
    tester,
  ) async {
    final result = Completer<Uint8List?>();
    final catalog = _Catalog()..pick = () => result.future;
    await catalog.open(tester);
    await tap(tester, 'Из файла');
    await tap(tester, 'Выбрать JSON', settle: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(catalog.picks, 1);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Из файла'),
          )
          .onPressed,
      isNull,
    );
    await catalog.client.refreshRouteCatalog();
    result.complete(bytes);
    await tester.pumpAndSettle();
    expect(catalog.writes, isEmpty);
    expect(find.textContaining('Каталог изменился'), findsWidgets);
  });
}
