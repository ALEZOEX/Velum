import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/geo_file_picker.dart';
import 'package:velum/route_exchange.dart';

import 'incy_clipboard_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const picker = MethodChannel('plugins.flutter.io/file_selector');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late File file;
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('routing-boundary-');
    file = File('${dir.path}/profile.json');
    messenger.setMockMethodCallHandler(picker, (_) async => [file.path]);
    addTearDown(() {
      messenger.setMockMethodCallHandler(picker, null);
      dir.deleteSync(recursive: true);
    });
  });

  Future<RoutingImportPreview> fromFile(List<int> bytes) async {
    await file.writeAsBytes(bytes);
    final text = await pickRoutingProfileFile(android: false);
    return previewRoutingImport(text!, android: false);
  }

  Future<void> rejectBoth(String text) async {
    expect(
      () => previewRoutingImport(text, android: false),
      throwsFormatException,
    );
    await expectLater(fromFile(utf8.encode(text)), throwsFormatException);
  }

  const profile =
      r'{"format":"velum-routing","routeMode":"rules","rules":['
      r'{"type":"process","value":"tool\ud801\udc00","action":"direct"}]}';

  test(
    'file and paste preserve paired escapes and reject lone surrogates',
    () async {
      final pasted = previewRoutingImport(profile, android: false);
      final picked = await fromFile(utf8.encode(profile));
      expect(picked.profile.rules, pasted.profile.rules);
      expect(picked.profile.rules.single['value'], 'tool\u{10400}');
      for (final half in [r'\ud801', r'\udc00']) {
        await rejectBoth(profile.replaceFirst(half, ''));
      }
    },
  );

  test('file and paste reject ambiguous direct rules before review', () async {
    final incy = jsonEncode(incyClipboardFixture);
    for (final text in [
      profile.replaceFirst('"action"', r'"act\u0069on":"block","action"'),
      profile.replaceFirst('{', '{"DirectIp":["0.0.0.0/0"],'),
      '$profile\n$incy',
      incy.replaceFirst('{', '{"format":"velum-routing",'),
      incy.replaceFirst('{', '{"defaultAction":"direct",'),
      incy.replaceFirst('{', r'{"Direct\u0049p":["0.0.0.0/0"],'),
    ]) {
      await rejectBoth(text);
    }
  });

  test('desktop rejects malformed UTF-8 inside a process name', () async {
    final bytes = utf8.encode(profile);
    bytes[profile.indexOf('tool')] = 0xff;
    await expectLater(fromFile(bytes), throwsFormatException);
  });
}
