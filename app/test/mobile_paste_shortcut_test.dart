import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';

const _source = 'https://sub.invalid/hidden-token';
final _field = find.byKey(const ValueKey('arena-import-input'));

class _Client extends Fake implements VelumClient {
  @override
  bool androidVpn = true;
  @override
  bool get supportsSubscriptionRouting => false;
  @override
  final subscriptions = <Subscription>[];
  @override
  String get lastImportSummary => '';
  final imports = <String>[];

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports.add(text);
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  late _Client client;
  late Future<String?> Function() read;
  late int reads;
  late Future<String?> Function() scan;
  final calls = <String>[];

  Future<void> mount(WidgetTester tester) async {
    client = _Client();
    reads = 0;
    read = () async => _source;
    final messenger = tester.binding.defaultBinaryMessenger;
    const vpn = MethodChannel('app.velum/vpn');
    calls.clear();
    scan = () async => null;
    messenger.setMockMethodCallHandler(vpn, (call) async {
      calls.add(call.method);
      return scan();
    });
    addTearDown(() => messenger.setMockMethodCallHandler(vpn, null));
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      return {'text': await read()};
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Row(
              children: [
                TextButton(
                  onPressed: () => showArenaImport(context, client),
                  child: const Text('Open'),
                ),
                TextButton(
                  onPressed: () =>
                      showArenaImport(context, client, paste: true),
                  child: const Text('Paste'),
                ),
                TextButton(
                  onPressed: () =>
                      showArenaImport(context, client, camera: true),
                  child: const Text('Camera'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('ordinary import reads only on explicit paste', (tester) async {
    await mount(tester);
    await _tap(tester, 'Open');
    expect(calls, isEmpty);
    expect(reads, 0);
    await _tap(tester, 'Вставить');
    expect(reads, 1);
    expect(find.text('HTTPS-подписка'), findsOneWidget);
    expect(client.imports, isEmpty);
  });

  testWidgets('shortcut previews once and waits for confirmation', (
    tester,
  ) async {
    await mount(tester);
    await _tap(tester, 'Paste');
    expect(find.text('HTTPS-подписка'), findsOneWidget);
    expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
    expect(
      find.textContaining('hidden-token', findRichText: true),
      findsNothing,
    );
    await _tap(tester, 'Указать User-Agent');
    expect(reads, 1);
    expect(client.imports, isEmpty);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [_source]);
  });

  testWidgets('pending paste cannot replace newer input or run twice', (
    tester,
  ) async {
    await mount(tester);
    final result = Completer<String>();
    read = () => result.future;
    await _tap(tester, 'Paste');
    await _tap(tester, 'Вставить');
    expect(reads, 1);
    const fresh = 'https://sub.invalid/edited';
    await tester.enterText(_field, fresh);
    result.complete(_source);
    await tester.pumpAndSettle();
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [fresh]);
  });

  testWidgets('late result ignored after closing', (tester) async {
    await mount(tester);
    final result = Completer<String>();
    read = () => result.future;
    await _tap(tester, 'Paste');
    expect(reads, 1);
    await _tap(tester, 'Отмена');
    expect(find.byType(ArenaImport), findsNothing);
    result.complete(_source);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(client.imports, isEmpty);
  });

  testWidgets('empty and denied clipboard give safe feedback and retry', (
    tester,
  ) async {
    await mount(tester);
    read = () async => '  ';
    await _tap(tester, 'Paste');
    expect(find.text('В буфере обмена нет текста.'), findsOneWidget);
    read = () async => throw PlatformException(code: 'deny', message: _source);
    await _tap(tester, 'Вставить');
    expect(find.text('Не удалось прочитать буфер обмена.'), findsOneWidget);
    expect(
      find.textContaining('hidden-token', findRichText: true),
      findsNothing,
    );
    read = () async => _source;
    await _tap(tester, 'Вставить');
    expect(find.text('HTTPS-подписка'), findsOneWidget);
    expect(reads, 3);
    expect(client.imports, isEmpty);
  });

  testWidgets('camera cancellation leaves the form open without retrying', (
    tester,
  ) async {
    await mount(tester);
    await _tap(tester, 'Camera');
    expect(calls, ['scanQr']);
    expect(reads, 0);
    expect(client.imports, isEmpty);
    await _tap(tester, 'Отмена');
    expect(calls, ['scanQr']);
  });

  testWidgets('camera denial keeps file fallback and hides platform errors', (
    tester,
  ) async {
    await mount(tester);
    scan = () async => throw PlatformException(code: 'deny', message: _source);
    await _tap(tester, 'Camera');
    expect(find.textContaining('Камера недоступна.'), findsOneWidget);
    expect(find.textContaining('hidden-token'), findsNothing);
    expect(find.text('QR из файла'), findsOneWidget);
    expect(calls, ['scanQr']);
    expect(reads, 0);
    expect(client.imports, isEmpty);
  });

  testWidgets('camera waits for confirmation before contacting provider', (
    tester,
  ) async {
    await mount(tester);
    scan = () async => _source;
    await _tap(tester, 'Camera');
    expect(find.text('Загрузить подписку?'), findsOneWidget);
    expect(find.textContaining('hidden-token'), findsNothing);
    await tester.tap(find.text('Отмена').last);
    await tester.pumpAndSettle();
    expect(calls, ['scanQr']);
    expect(reads, 0);
    expect(client.imports, isEmpty);
  });

  testWidgets('desktop ignores the mobile shortcuts', (tester) async {
    await mount(tester);
    client.androidVpn = false;
    await _tap(tester, 'Paste');
    expect(reads, 0);
    await _tap(tester, 'Отмена');
    await _tap(tester, 'Camera');
    expect(calls, isEmpty);
  });
}
