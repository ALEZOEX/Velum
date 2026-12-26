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

const _first = 'geosite:alpha';
const _second = 'geosite:bravo';
// Equal sizes force digest matching. Preserve the final newline on import.
const _files = {
  _first: '{"rules":[{"domain":["a.test"]}]}\n',
  _second: '{"rules":[{"domain":["b.test"]}]}\n',
};

Uint8List _bundle({bool corrupt = false}) => utf8.encode(
  jsonEncode([
    'velum-geo-v1',
    _files[_first],
    corrupt
        ? _files[_second]!.replaceFirst('b.test', 'c.test')
        : _files[_second],
  ]),
);

Map<String, dynamic> _body(String id) => {
  'id': id,
  'data': base64Encode(utf8.encode(_files[id]!)),
};

final _import = find.byTooltip('Импорт геобаз из файла');
final _success = find.text('Установлено из файла — 2 из 2.');

class _Catalog {
  final installed = <String>{};
  final writes = <Map<String, dynamic>>[];
  final unexpected = <String>[];
  int picks = 0;
  bool rejectSecond = false;
  Completer<void>? publish;
  Future<Uint8List?> Function() pick = () async => _bundle();

  Map<String, dynamic> _row(String id) {
    final bytes = utf8.encode(_files[id]!);
    final digest = sha256.convert(bytes).toString();
    final version = 'ab' * 20;
    return {
      'id': id,
      'count': 1,
      'size': bytes.length,
      'sha256': digest,
      'version': version,
      'installed': installed.contains(id),
      if (installed.contains(id)) ...{
        'installedVersion': version,
        'installedSha256': digest,
      },
    };
  }

  late final client = VelumClient.android(
    directory: Directory('unused'),
    request: (method, body) async {
      if (method == 'geodata/import' && body != null) {
        writes.add(body);
        if (publish != null) await publish!.future;
        if (rejectSecond && body['id'] == _second) return {'error': 'cache'};
        installed.add(body['id'] as String);
      } else if (method != 'geodata' || body != null) {
        unexpected.add(method);
      }
      return {'entries': _files.keys.map(_row).toList()};
    },
  );

  Iterable<String> get current =>
      client.datasets.where((e) => e.installed).map((e) => e.id);

  Future<void> open(WidgetTester tester) async {
    addTearDown(client.dispose);
    addTearDown(() => expect(unexpected, isEmpty));
    const channel = MethodChannel('app.velum/vpn');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'pickGeo') unexpected.add(call.method);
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
    expect(_import, findsOneWidget);
  }

  Future<void> preview(WidgetTester tester) async {
    await open(tester);
    await tester.tap(_import);
    // The background progress bar keeps animating behind the dialog.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(picks, 1);
    expect(writes, isEmpty);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Установить наборы из файла?'), findsOneWidget);
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('manual selection survives cancelling the picker and consent', (
    tester,
  ) async {
    final catalog = _Catalog()..pick = () async => null;
    await catalog.open(tester);
    await tester.tap(find.byTooltip('Выбрать наборы'));
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey(_first));
    await tester.tap(first.hitTestable());
    await tester.pumpAndSettle();

    void checkSelection() {
      expect(tester.widget<CheckboxListTile>(first).value, isTrue);
      expect(find.text('Скачать выбранные (1)'), findsOneWidget);
      expect(find.byTooltip('Отменить выбор').hitTestable(), findsOneWidget);
      expect(_import.hitTestable(), findsOneWidget);
      expect(catalog.writes, isEmpty);
    }

    checkSelection();
    await tester.tap(_import);
    await tester.pumpAndSettle();
    expect(catalog.picks, 1);
    checkSelection();

    catalog.pick = () async => _bundle(corrupt: true);
    await tester.tap(_import);
    await tester.pumpAndSettle();
    expect(find.textContaining('Файл не совпадает'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    checkSelection();

    catalog.pick = () async => _bundle();
    await tester.tap(_import);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Установить (2)').hitTestable(), findsOneWidget);
    expect(catalog.writes, isEmpty);
    await _tap(tester, 'Отмена');
    checkSelection();

    await tester.tap(find.byTooltip('Отменить выбор'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Выбрать наборы').hitTestable(), findsOneWidget);
    expect(_import.hitTestable(), findsOneWidget);
  });

  testWidgets('cancelling the preview leaves both datasets untouched', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.preview(tester);
    await _tap(tester, 'Отмена');
    expect(find.byType(AlertDialog), findsNothing);
    expect(catalog.writes, isEmpty);
    expect(catalog.current, isEmpty);
  });

  testWidgets('each import uses the new inventory returned by the service', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.preview(tester);
    await _tap(tester, 'Установить (2)');
    expect(catalog.writes, [_body(_first), _body(_second)]);
    expect(catalog.current, [_first, _second]);
    expect(_success, findsWidgets);
  });

  testWidgets('current datasets are excluded from consent and writes', (
    tester,
  ) async {
    final catalog = _Catalog()..installed.add(_first);
    await catalog.preview(tester);
    await _tap(tester, 'Установить (1)');
    expect(catalog.writes, [_body(_second)]);
    expect(catalog.current, [_first, _second]);
  });

  testWidgets(
    'a corrupt second digest rejects the entire bundle before consent',
    (tester) async {
      final catalog = _Catalog()..pick = () async => _bundle(corrupt: true);
      await catalog.open(tester);
      await tester.tap(_import);
      await tester.pumpAndSettle();
      expect(catalog.picks, 1);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('Файл не совпадает'), findsOneWidget);
      expect(catalog.writes, isEmpty);
      expect(catalog.current, isEmpty);
    },
  );

  testWidgets('a rejected second import preserves the first without retry', (
    tester,
  ) async {
    final catalog = _Catalog()..rejectSecond = true;
    await catalog.preview(tester);
    await _tap(tester, 'Установить (2)');
    expect(catalog.writes, [_body(_first), _body(_second)]);
    expect(catalog.current, [_first]);
    expect(_success, findsNothing);
    expect(find.textContaining(DatasetIssue.cache.message), findsWidgets);
    expect(
      find.text('Установка прервана. Установлено — 1 из 2.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'a pending picker cannot be opened twice and cancellation is silent',
    (tester) async {
      final result = Completer<Uint8List?>();
      final catalog = _Catalog()..pick = () => result.future;
      await catalog.open(tester);
      final position = tester.getCenter(_import);
      await tester.tapAt(position);
      await tester.pump();
      await tester.tapAt(position);
      await tester.pump();
      expect(catalog.picks, 1);
      result.complete(null);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(catalog.writes, isEmpty);
    },
  );

  testWidgets('a catalog refresh invalidates the open confirmation', (
    tester,
  ) async {
    final catalog = _Catalog();
    await catalog.preview(tester);
    await catalog.client.refreshRouteCatalog();
    await tester.pump();
    await _tap(tester, 'Установить (2)');
    expect(catalog.writes, isEmpty);
    expect(
      find.textContaining('Каталог или подключение изменились'),
      findsWidgets,
    );
  });

  testWidgets('stop lets the pending import finish but never starts the next', (
    tester,
  ) async {
    final firstWrite = Completer<void>();
    final catalog = _Catalog()..publish = firstWrite;
    await catalog.preview(tester);
    await tester.tap(find.text('Установить (2)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(catalog.writes, [_body(_first)]);
    final stop = find.text('Остановить после текущего набора');
    await tester.ensureVisible(stop);
    await tester.pump();
    expect(stop.hitTestable(), findsOneWidget);
    await tester.tap(stop);
    await tester.pump();
    firstWrite.complete();
    await tester.pumpAndSettle();
    expect(catalog.writes, [_body(_first)]);
    expect(catalog.current, [_first]);
    expect(_success, findsNothing);
  });
}
