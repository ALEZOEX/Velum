import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_vpn.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dataset.dart';

const id = 'geosite:sample';
final sample = utf8.encode('{"rules":[]}\n');

Map<String, dynamic> inventory(
  Uint8List bytes, {
  bool installed = false,
  Map<String, dynamic> changes = const {},
}) {
  final digest = sha256.convert(bytes).toString();
  final version = 'a' * 40;
  return {
    'entries': [
      {
        'id': id,
        'size': bytes.length,
        'sha256': digest,
        'version': version,
        'count': 1,
        'installed': installed,
        if (installed) 'installedVersion': version,
        if (installed) 'installedSha256': digest,
        ...changes,
      },
    ],
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('invalid, stale or blocked files never reach the service', () async {
    final calls = <String>[];
    var rows = inventory(sample);
    final client = VelumClient(
      daemonRequest: (path, body) async {
        calls.add(path);
        return rows;
      },
    );
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();
    final entry = client.datasets.single;
    for (final bytes in [
      Uint8List(0),
      Uint8List(sample.length),
      Uint8List(2097153),
    ]) {
      await expectLater(
        client.importGeoFile(entry, bytes),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            DatasetIssue.integrity.message,
          ),
        ),
      );
      expect(client.datasets.single, same(entry));
    }
    await client.refreshRouteCatalog();
    await expectLater(
      client.importGeoFile(entry, sample),
      throwsFormatException,
    );
    rows = inventory(sample, changes: {'localError': 'cache'});
    await client.refreshRouteCatalog();
    await expectLater(
      client.importGeoFile(client.datasets.single, sample),
      throwsFormatException,
    );
    expect(calls, ['geodata', 'geodata', 'geodata']);
  });

  test(
    '2 MiB view is snapshotted, sent once and excludes other writes',
    () async {
      final source = Uint8List(2097154)..fillRange(0, 2097154, 42);
      final view = Uint8List.sublistView(source, 1, source.length - 1);
      final before = inventory(view);
      final after = inventory(view, installed: true);
      final encoded = base64Encode(view);
      final writes = <Object?>[];
      final client = VelumClient(
        daemonRequest: (path, body) async {
          if (body == null) return before;
          writes.add([path, body]);
          return after;
        },
      );
      addTearDown(client.dispose);
      await client.refreshRouteCatalog();
      final entry = client.datasets.single;
      final task = client.importGeoFile(entry, view);
      source[1] = 0;
      await expectLater(
        client.refreshRouteCatalog(install: id),
        throwsFormatException,
      );
      await expectLater(
        client.importGeoFile(entry, view),
        throwsFormatException,
      );
      await task;
      expect(writes, [
        [
          'geodata/import',
          {'id': id, 'data': encoded},
        ],
      ]);
      expect(client.routeCatalog['geosite'], {'sample'});
      await expectLater(
        client.importGeoFile(client.datasets.single, view),
        throwsFormatException,
      );
      expect(writes, hasLength(1));
    },
  );

  test('a failed rescan keeps the integrity error and discards stale state', () async {
    final requests = <String>[];
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (method, body) async {
        requests.add(method);
        if (requests.length == 1) return inventory(sample);
        if (method == 'geodata/import') return {'error': 'integrity'};
        throw const FormatException('private path in diagnostic');
      },
    );
    addTearDown(client.dispose);
    await client.refreshRouteCatalog();
    await expectLater(
      client.importGeoFile(client.datasets.single, sample),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'original failure',
          DatasetIssue.integrity.message,
        ),
      ),
    );
    expect(requests, ['geodata', 'geodata/import', 'geodata']);
    expect(client.datasets, isEmpty);
  });

  test('a mismatched receipt cannot publish an installed dataset', () async {
    for (final patch in [
      {'id': 'geoip:sample'},
      {'size': sample.length + 1},
      {'version': 'b' * 40},
      {'sha256': 'b' * 64},
      {'installedVersion': 'b' * 40},
      {'installedSha256': 'b' * 64},
      {'installedSha256': null},
      {'installedVersion': null},
      {'installed': false},
    ]) {
      final client = VelumClient(
        daemonRequest: (path, body) async => body == null
            ? inventory(sample)
            : inventory(sample, installed: true, changes: patch),
      );
      addTearDown(client.dispose);
      await client.refreshRouteCatalog();
      await expectLater(
        client.importGeoFile(client.datasets.single, sample),
        throwsFormatException,
      );
      expect(client.datasets, isEmpty);
    }
  });

  test(
    'shutdown cancels pending verification and ignores late replies',
    () async {
      for (final large in [false, true]) {
        final bytes = large ? Uint8List(65536) : sample;
        final reply = Completer<Map<String, dynamic>>();
        var sent = false;
        final client = VelumClient(
          daemonRequest: (path, body) async {
            if (body == null) return inventory(bytes);
            sent = true;
            return reply.future;
          },
        );
        addTearDown(client.dispose);
        await client.refreshRouteCatalog();
        final result = expectLater(
          client.importGeoFile(client.datasets.single, bytes),
          throwsFormatException,
        );
        await client.shutdown();
        reply.complete(inventory(bytes, installed: true));
        await result;
        expect(sent, !large);
        expect(client.datasets, isEmpty);
      }
    },
  );

  test(
    'Android sends JSON only, rescans after failed import and accepts repair',
    () async {
      const channel = MethodChannel('app.velum/vpn');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      var fail = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'directory') {
          return Directory('unused').absolute.path;
        }
        calls.add(call.method);
        if (call.method == 'geodata') {
          return jsonEncode(
            inventory(sample, changes: {'localError': 'integrity'}),
          );
        }
        expect(jsonDecode(call.arguments as String), {
          'id': id,
          'data': base64Encode(sample),
        });
        if (fail) return '{"error":"integrity"}';
        return jsonEncode(inventory(sample, installed: true));
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final client = await createAndroidClient();
      addTearDown(client.dispose);
      await client.refreshRouteCatalog();
      await expectLater(
        client.importGeoFile(client.datasets.single, sample),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            DatasetIssue.integrity.message,
          ),
        ),
      );
      fail = false;
      await client.importGeoFile(client.datasets.single, sample);
      expect(calls, ['geodata', 'geodata/import', 'geodata', 'geodata/import']);
      expect(client.datasets.single.installed, isTrue);
    },
  );
}
