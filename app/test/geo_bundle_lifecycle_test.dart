import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_catalog_page.dart';

final _files = {
  for (var i = 0; i < 45; i++)
    'geosite:test$i': '{"rules":[{"domain":["a$i.test"]}]}\n',
};
final _bundle = utf8.encode(jsonEncode(['velum-geo-v1', ..._files.values]));
final _pick = find.widgetWithIcon(IconButton, Icons.file_open_outlined);
final _success = find.text('Установлено из файла — 45 из 45.');

class _Catalog {
  final writes = <String>[];
  final installed = <String>[];
  final second = Completer<void>();
  String? reject;
  String? outdated;
  late final client =
      VelumClient.android(
          directory: Directory('unused'),
          request: (method, body) async {
            if (method == 'geodata/import') {
              final id = body!['id'] as String;
              writes.add(id);
              if (writes.length == 2) await second.future;
              if (id == reject) return {'error': 'cache'};
              if (id == outdated) outdated = null;
              installed.add(id);
            } else {
              expect(method, 'geodata');
            }
            return {'entries': _files.keys.map(row).toList()};
          },
        )
        ..profiles.addAll(const [
          Profile('http://a.invalid:80', 'a'),
          Profile('http://b.invalid:80', 'b'),
        ]);

  Map<String, dynamic> row(String id) {
    final bytes = utf8.encode(_files[id]!);
    final digest = sha256.convert(bytes).toString();
    return {
      'id': id,
      'size': bytes.length,
      'count': 1,
      'version': 'a' * 40,
      'sha256': digest,
      'installed': installed.contains(id) || id == outdated,
      if (id == outdated) ...{
        'updateAvailable': true,
        'installedVersion': 'b' * 40,
        'installedSha256': 'c' * 64,
      } else if (installed.contains(id)) ...{
        'installedVersion': 'a' * 40,
        'installedSha256': digest,
      },
    };
  }

  Future<void> open(WidgetTester tester, {Future<Uint8List>? pick}) async {
    addTearDown(client.dispose);
    const channel = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'pickGeo');
      return pick ?? Future.value(_bundle);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(home: RouteCatalogPage(client: client)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> start(WidgetTester tester) async {
    await open(tester);
    await tester.tap(_pick);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Установить (45)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(writes, _files.keys.take(2));
    expect(installed, _files.keys.take(1));
  }
}

void _background(WidgetTester tester) {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

void main() {
  testWidgets(
    'a mixed pack resumes after a failure without rewriting current files',
    (tester) async {
      final ids = _files.keys.toList();
      final catalog = _Catalog()
        ..installed.addAll([ids.first, ids.last])
        ..outdated = ids[1]
        ..reject = ids[22]
        ..second.complete();
      await catalog.open(tester);

      Future<void> preview(int skipped) async {
        await tester.tap(_pick);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(
          find.text('Уже установлено — $skipped. Эти наборы пропустим.'),
          findsOneWidget,
        );
      }

      await preview(2);
      await tester.tap(find.text('Наборы к установке — 43'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.text('GeoSite · test0')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('GeoSite · test1 — обновление'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(catalog.writes, isEmpty);

      await preview(2);
      await tester.tap(find.text('Установить (43)'));
      await tester.pumpAndSettle();
      expect(catalog.writes, ids.sublist(1, 23));
      expect(
        find.text('Установка прервана. Установлено — 21 из 43.'),
        findsOneWidget,
      );
      expect(find.textContaining('Выберите тот же файл'), findsOneWidget);

      catalog.reject = null;
      await preview(23);
      await tester.tap(find.text('Установить (22)'));
      await tester.pumpAndSettle();
      expect(catalog.writes, [...ids.sublist(1, 23), ...ids.sublist(22, 44)]);
      expect(catalog.installed, unorderedEquals(ids));
      expect(find.text('Установлено из файла — 22 из 22.'), findsOneWidget);
      expect(find.text('Пропущено актуальных наборов — 23.'), findsOneWidget);

      await tester.tap(_pick);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Все наборы из файла уже установлены.'), findsOneWidget);
      expect(catalog.writes, hasLength(44));
    },
  );

  for (final reason in [
    'inactive',
    'background',
    'dispose',
    'server',
    'client',
  ]) {
    testWidgets('stop after the pending file on $reason', (tester) async {
      final catalog = _Catalog();
      await catalog.start(tester);
      switch (reason) {
        case 'inactive':
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        case 'background':
          _background(tester);
        case 'dispose':
          await tester.pumpWidget(const SizedBox());
        case 'server':
          catalog.client.selected = 1;
        case 'client':
          await _Catalog().open(tester);
          expect(find.textContaining('Установка —'), findsNothing);
          expect(tester.widget<IconButton>(_pick).onPressed, isNotNull);
      }
      catalog.second.complete();
      await tester.pumpAndSettle();
      expect(catalog.writes, _files.keys.take(2));
      expect(
        catalog.client.datasets.where((e) => e.installed).map((e) => e.id),
        _files.keys.take(2),
      );
      expect(_success, findsNothing);
      if (reason == 'inactive' || reason == 'background') {
        expect(find.text('Установка остановлена.'), findsOneWidget);
        expect(find.textContaining('Выберите тот же файл'), findsOneWidget);
      }
      if (reason != 'dispose') {
        expect(tester.widget<IconButton>(_pick).onPressed, isNotNull);
      }
    });
  }

  testWidgets(
    'picker survives background, completed receipt belongs to one client',
    (tester) async {
      final catalog = _Catalog()..second.complete();
      final result = Completer<Uint8List>();
      await catalog.open(tester, pick: result.future);
      await tester.tap(_pick);
      await tester.pump();
      _background(tester);
      result.complete(_bundle);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Установить (45)'));
      await tester.pumpAndSettle();
      expect(catalog.installed, _files.keys);
      expect(_success, findsOneWidget);
      await _Catalog().open(tester);
      expect(_success, findsNothing);
    },
  );

  testWidgets('server replacement during file selection invalidates the pick', (
    tester,
  ) async {
    final catalog = _Catalog();
    final result = Completer<Uint8List>();
    await catalog.open(tester, pick: result.future);
    await tester.tap(_pick);
    await tester.pump();
    catalog.client.profiles[0] = const Profile('http://c.invalid:80', 'c');
    result.complete(_bundle);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.widget<IconButton>(_pick).onPressed, isNotNull);
    expect(catalog.writes, isEmpty);
  });

  testWidgets('a stale picker cannot block or finish another client’s import', (
    tester,
  ) async {
    final oldPick = Completer<Uint8List>();
    final first = _Catalog();
    await first.open(tester, pick: oldPick.future);
    await tester.tap(_pick);
    await tester.pump();
    final second = _Catalog();
    await second.start(tester);
    oldPick.complete(_bundle);
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);
    expect(tester.widget<IconButton>(_pick).onPressed, isNull);
    expect(first.writes, isEmpty);
    second.second.complete();
    await tester.pumpAndSettle();
    expect(second.installed, _files.keys);
    expect(_success, findsOneWidget);
  });
}
