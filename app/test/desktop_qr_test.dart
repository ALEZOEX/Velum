import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_qr_import.dart';
import 'package:velum/desktop_qr.dart';

const _profile = 'trojan://synthetic@192.0.2.1:443#lab';
const _feed = 'https://sub.example.org/feed?token=synthetic';

class _Client extends Fake implements VelumClient {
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

Future<Uint8List> _png(
  List<String> codes, {
  int side = 320,
  int? width,
  bool faded = false,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  if (!faded) canvas.drawColor(Colors.white, ui.BlendMode.src);
  final ink = faded ? const Color(0x10000000) : Colors.black;
  canvas.translate(20, 20);
  for (final code in codes) {
    QrPainter(
      data: code,
      version: QrVersions.auto,
      eyeStyle: QrEyeStyle(color: ink),
      dataModuleStyle: QrDataModuleStyle(color: ink),
    ).paint(canvas, Size.square(side - 40.0));
    canvas.translate(side.toDouble(), 0);
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    width ?? side * (codes.isEmpty ? 1 : codes.length),
    side,
  );
  try {
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    return Uint8List.sublistView(bytes!);
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File file;
  const channel = MethodChannel('velum/window');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-qr-');
    file = File('${directory.path}/private.png');
    if (Platform.isWindows) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'readLocalQrFile');
        expect(call.arguments, file.path);
        return await file.exists() ? await file.readAsBytes() : null;
      });
    }
  });
  tearDown(() async {
    if (Platform.isWindows) messenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test('reads one local PNG and downscales large images', () async {
    for (final side in [320, 1600]) {
      await file.writeAsBytes(await _png([_profile], side: side));
      expect(await readDesktopQr(file.path), _profile);
    }
  });

  test(
    'Windows decodes only native bytes even if the path is replaced',
    () async {
      final original = await _png([_profile]);
      await file.writeAsBytes(await _png([_feed]));
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'readLocalQrFile');
        expect(call.arguments, file.path);
        return original;
      });
      expect(await readDesktopQr(file.path), _profile);
    },
    skip: !Platform.isWindows,
  );

  test('accepts 4096 pixels and rejects a wider valid PNG', () async {
    await file.writeAsBytes(await _png([_profile], width: 4096));
    expect(await readDesktopQr(file.path), _profile);
    await file.writeAsBytes(await _png([_profile], width: 4097));
    await expectLater(readDesktopQr(file.path), throwsFormatException);
  });

  test('JPEG and WebP files are supported only on Linux', () async {
    // Synthetic _feed encoded by qrencode, converted with ImageMagick.
    for (final suffix in ['jpg', 'jpeg', 'webp']) {
      final fixture = suffix == 'jpeg' ? 'jpg' : suffix;
      file = await File('test/fixtures/qr.$fixture')
          .copy('${directory.path}/private.$suffix');
      if (Platform.isLinux) {
        expect(await readDesktopQr(file.path), _feed);
      } else {
        await expectLater(readDesktopQr(file.path), throwsFormatException);
      }
      await file.writeAsBytes(await _png([_profile]));
      await expectLater(readDesktopQr(file.path), throwsFormatException);
    }
  });

  test('rejects file errors without disclosing paths or contents', () async {
    Future<void> invalid(String path) => expectLater(
      readDesktopQr(path),
      throwsA(
        isA<FormatException>()
            .having((e) => e.source, 'source', isNull)
            .having((e) => e.message, 'message', isNot(contains('private')))
            .having((e) => e.message, 'message', isNot(contains('synthetic'))),
      ),
    );

    await invalid(file.path);
    await Directory(file.path).create();
    await invalid(file.path);
    await Directory(file.path).delete();
    await file.writeAsString(_feed);
    await invalid(file.path);
    await file.writeAsBytes(await _png([_profile]));
    final renamed = await file.copy('${directory.path}/private.txt');
    await invalid(renamed.path);
    if (Platform.isLinux) {
      final link = await Link('${directory.path}/private-link.png')
          .create(file.path);
      await invalid(link.path);
    }
    if (Platform.isWindows) {
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      await invalid(file.path);
    }
  });

  test(
    'rejects blank, transparent and multiple codes without revealing the path',
    () async {
      for (final image in [
        await _png([]),
        await _png([_profile], faded: true),
        await _png([_profile, _feed]),
        await _png([_profile, _profile]),
      ]) {
        await file.writeAsBytes(image);
        await expectLater(
          readDesktopQr(file.path),
          throwsA(
            isA<FormatException>()
                .having((e) => e.source, 'source', isNull)
                .having(
                  (e) => e.message,
                  'message',
                  isNot(contains('private.png')),
                ),
          ),
        );
      }
    },
  );

  test(
    'rejects malformed, oversized and animated PNG before scanning',
    () async {
      final valid = await _png([_profile]);
      final huge = Uint8List.fromList(valid);
      ByteData.sublistView(huge).setUint32(16, 0xffffffff);
      final animation = Uint8List.fromList(valid);
      ByteData.sublistView(animation).setUint32(37, 0x6163544c);
      for (final image in [
        Uint8List(64),
        Uint8List((Platform.isWindows ? 8 : 16) * 1024 * 1024 + 1),
        huge,
        animation,
        valid.sublist(0, valid.length - 1),
        [...valid, 0],
      ]) {
        await file.writeAsBytes(image);
        await expectLater(readDesktopQr(file.path), throwsFormatException);
      }
    },
  );

  testWidgets('desktop import requires a private explicit confirmation', (
    tester,
  ) async {
    final client = _Client();
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Import'))),
    );
    final context = tester.element(find.text('Import'));
    Future<bool> read(String payload) =>
        importMobileQr(context, client, readDesktopFile: () async => payload);

    for (final value in [
      'file:///private',
      'velum://add/$_feed',
      '$_profile\n$_feed',
    ]) {
      await expectLater(read(value), throwsFormatException);
    }
    await expectLater(
      importMobileQr(
        context,
        client,
        readDesktopFile: () async =>
            throw const FormatException(_feed, _profile),
      ),
      throwsA(
        isA<FormatException>()
            .having((e) => e.source, 'source', isNull)
            .having((e) => e.message, 'message', isNot(contains('synthetic'))),
      ),
    );
    final reject = read(_feed);
    await tester.pumpAndSettle();
    expect(find.textContaining('sub.example.org'), findsOneWidget);
    expect(find.textContaining('synthetic'), findsNothing);
    expect(client.imports, isEmpty);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(await reject, isFalse);
    expect(client.imports, isEmpty);

    final accept = read(_profile);
    await tester.pumpAndSettle();
    expect(find.textContaining('TROJAN'), findsOneWidget);
    expect(find.textContaining('synthetic'), findsNothing);
    expect(client.imports, isEmpty);
    await tester.tap(find.text('Добавить'));
    await tester.pumpAndSettle();
    expect(await accept, isTrue);
    expect(client.imports, [_profile]);
  });
}
