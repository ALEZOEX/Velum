import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';
import 'package:velum/import_preview.dart';
import 'package:velum/imports.dart';
import 'package:velum/profile_file.dart';

const _channel = MethodChannel('app.velum/vpn');

Map<String, dynamic> _node(String tag, int id) => {
  'tag': tag,
  'protocol': 'vless',
  'settings': {
    'address': 'shared.invalid',
    'port': 443,
    'id': '00000000-0000-4000-8000-000000000001',
  },
  'streamSettings': {
    'security': 'tls',
    'network': id.isEven ? 'tcp' : 'xhttp',
    'tlsSettings': {'serverName': 'front$id.invalid'},
    if (id.isOdd) 'xhttpSettings': {'path': '/host$id', 'host': 'cdn.invalid'},
  },
};

String _document(int count) => jsonEncode([
  {
    'remarks': 'Auto',
    'observatory': {'probeURL': 'https://ignored.invalid/secret'},
    'routing': {
      'balancers': [
        {
          'selector': ['member-'],
          'strategy': {'type': 'leastPing'},
        },
      ],
    },
    'outbounds': [for (var i = 1; i < count - 1; i++) _node('member-$i', i)],
  },
  for (var i = 1; i <= count; i++)
    {
      'remarks': 'Node $i',
      'outbounds': [_node('proxy', i)],
      'dns': {
        'servers': ['ignored.invalid'],
      },
      'routing': {
        'rules': [
          {'type': 'field', 'outboundTag': 'direct', 'network': 'tcp,udp'},
        ],
      },
    },
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/file_selector'),
      null,
    );
  });

  test(
    'full file keeps named members and non-members without importing policy',
    () async {
      final doc = _document(193);
      final original = parseSubscription(doc, fullXray: true);
      expect(original.autoTransports, hasLength(191));
      for (final value in [doc, ' ' * maxImportBytes + doc]) {
        await expectLater(parseImportDraft(value), throwsFormatException);
        final parsed =
            await parseImportDraft(value, fromFile: true) as XrayServerFile;
        expect(parsed.received, 193);
        expect(
          parsed.profiles.map((p) => p.uri),
          original.profiles.map((p) => p.uri),
        );
        expect(parsed.profiles.map((p) => p.sni).toSet(), hasLength(193));
        expect(parsed.profiles[191].sni, 'front192.invalid');
        expect(parsed.profiles.last.name, 'Node 193');
        expect(parsed.profiles.every((p) => p.subscriptionId == null), isTrue);
        expect(parsed.routing, isNull);
        expect(parsed.autoGroups, 0);
        expect(parsed.autoTransports, isEmpty);
        expect(parsed.profiles.clear, throwsUnsupportedError);
      }
    },
  );

  test(
    'never partially accept invalid nodes, unknown fields or non-JSON imports',
    () async {
      final valid = _document(5);
      for (final invalid in [
        valid.replaceFirst('"protocol":"vless"', '"protocol":"unknown"'),
        valid.replaceFirst('"remarks"', '"remarks":"duplicate","remarks"'),
        valid.replaceFirst('"remarks"', '"unexpected":true,"remarks"'),
        '$valid\nhttps://ignored.invalid/secret',
        ' ' * maxImportBytes + 'https://ignored.invalid/secret',
        ' ' * maxFullXrayBytes + valid,
      ]) {
        await expectLater(
          parseImportDraft(invalid, fromFile: true),
          throwsA(
            isA<FormatException>().having(
              (e) => e.toString(),
              'redaction',
              isNot(contains('ignored.invalid')),
            ),
          ),
        );
      }
      expect(
        await parseImportDraft('https://example.invalid/path', fromFile: true),
        isNull,
      );
      expect(
        await parseImportDraft(jsonEncode(_node('one', 1)), fromFile: true),
        isNot(isA<XrayServerFile>()),
      );
    },
  );

  test('Android document failure hides the content URI and rejects oversized bytes', () async {
    final over = Uint8List(maxFullXrayBytes + 1);
    for (final input in [
      null,
      Uint8List(0),
      Uint8List.fromList([0xff]),
      over,
    ]) {
      messenger.setMockMethodCallHandler(_channel, (_) async => input);
      if (input == null) {
        expect(await pickProfileFile(android: true), isNull);
      } else {
        await expectLater(
          pickProfileFile(android: true),
          throwsFormatException,
        );
      }
    }
    messenger.setMockMethodCallHandler(_channel, (_) async {
      throw PlatformException(
        code: 'profiles_invalid',
        details: 'content://private/secret',
      );
    });
    await expectLater(
      pickProfileFile(android: true),
      throwsA(
        isA<FormatException>().having(
          (e) => e.toString(),
          'error',
          isNot(contains('secret')),
        ),
      ),
    );
  });

  test(
    'desktop file selection reads the original document with a byte limit',
    () async {
      final dir = Directory.systemTemp.createTempSync('velum-server-file-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/servers.json');
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/file_selector'),
        (call) async => [file.path],
      );
      final data = ' ' * maxImportBytes + _document(5);
      await file.writeAsString(data);
      expect(await pickProfileFile(android: false), data);
      await file.writeAsString('x' * (maxFullXrayBytes + 1));
      await expectLater(pickProfileFile(android: false), throwsFormatException);
    },
  );

  testWidgets(
    'only an explicit local server extraction saves, without rules or DNS',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('velum-xray-file-');
      final client = VelumClient.android(
        directory: dir,
        request: (method, body) async =>
            fail('Unexpected service call $method'),
      );
      addTearDown(() {
        client.dispose();
        dir.deleteSync(recursive: true);
      });
      final bytes = utf8.encode(_document(4));
      messenger.setMockMethodCallHandler(_channel, (call) async {
        expect(call.method, 'pickProfiles');
        return bytes;
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showArenaImport(context, client),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String text) async {
        final target = find.text(text);
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap('Open');
      await tap('Файл');
      expect(
        find.textContaining(
          'Правила, DNS и автоподбор из файла не применятся.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('ignored.invalid'), findsNothing);
      expect(find.textContaining('front1.invalid'), findsNothing);
      expect(client.profiles, isEmpty);
      await tap('Очистить');
      expect(find.text('Добавить только серверы'), findsNothing);
      expect(client.profiles, isEmpty);
      await tap('Файл');
      await tap('Добавить только серверы');
      for (
        var i = 0;
        i < 250 && find.byType(ArenaImport).evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
      }
      expect(find.byType(ArenaImport), findsNothing);
      expect(client.profiles, hasLength(4));
      expect(client.subscriptions, isEmpty);
      final saved = File('${dir.path}/profiles.json').readAsStringSync();
      expect(saved, isNot(contains('ignored.invalid')));
      expect(saved, isNot(contains('outboundTag')));
      expect(saved, isNot(contains('observatory')));
    },
  );
}
