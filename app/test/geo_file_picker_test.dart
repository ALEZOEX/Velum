import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/geo_file_picker.dart';

const _limit = 2 * 1024 * 1024;
const _desktop = MethodChannel('plugins.flutter.io/file_selector');
const _android = MethodChannel('app.velum/vpn');

class _ChangingFile extends Fake implements File {
  _ChangingFile(this.file, this.handle);

  final File file;
  final _ChangingHandle handle;

  @override
  String get path => file.path;
  @override
  bool get isAbsolute => file.isAbsolute;
  @override
  Directory get parent => file.parent;
  @override
  Future<FileStat> stat() => file.stat();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      handle;
}

class _ChangingHandle extends Fake implements RandomAccessFile {
  _ChangingHandle(this.size);
  int size;
  int requested = 0;
  bool closed = false;

  @override
  Future<int> length() async => size;
  @override
  Future<Uint8List> read(int count) async {
    requested += count;
    size++;
    return Uint8List(count);
  }

  @override
  Future<void> close() async => closed = true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final rejected = throwsA(
    isA<FormatException>().having(
      (e) => e.toString(),
      'message',
      isNot(contains('private')),
    ),
  );
  late Directory dir;
  late File file;
  String? selected;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('private-picker-');
    file = File('${dir.path}/private.JSON');
    selected = file.path;
    messenger.setMockMethodCallHandler(_desktop, (call) async {
      expect(call.method, 'openFile');
      expect(call.arguments['multiple'], false);
      expect(call.arguments['acceptedTypeGroups'].single['extensions'], [
        'json',
      ]);
      return selected == null ? null : [selected];
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_desktop, null);
    messenger.setMockMethodCallHandler(_android, null);
    dir.deleteSync(recursive: true);
  });

  test('cancellation is silent on both platforms', () async {
    selected = null;
    messenger.setMockMethodCallHandler(_android, (_) async => null);
    expect(await pickGeoFile(android: false), isNull);
    expect(await pickGeoFile(android: true), isNull);
  });

  test('desktop preserves exact bytes at the limit', () async {
    final bytes = Uint8List(_limit)..last = 255;
    file.writeAsBytesSync(bytes);
    expect(await pickGeoFile(android: false), bytes);
  });

  test(
    'desktop rejects missing, empty, oversized and non-JSON paths',
    () async {
      await expectLater(pickGeoFile(android: false), rejected);
      file.createSync();
      await expectLater(pickGeoFile(android: false), rejected);
      file.writeAsBytesSync(Uint8List(_limit + 1));
      await expectLater(pickGeoFile(android: false), rejected);
      selected = '${dir.path}/private.txt';
      File(selected!).writeAsStringSync('{}');
      await expectLater(pickGeoFile(android: false), rejected);
      selected = '${dir.path}/private-dir.json';
      Directory(selected!).createSync();
      await expectLater(pickGeoFile(android: false), rejected);
    },
  );

  test(
    'desktop rejects symbolic links and named pipes before opening',
    () async {
      file.writeAsStringSync('{}');
      selected = '${dir.path}/link.json';
      Link(selected!).createSync(file.path);
      await expectLater(pickGeoFile(android: false), rejected);
      selected = '${dir.path}/fifo.json';
      expect(Process.runSync('mkfifo', [selected!]).exitCode, 0);
      await expectLater(pickGeoFile(android: false), rejected);
    },
    skip: !Platform.isLinux,
  );

  test(
    'size changes before and during read fail closed without extra reads',
    () async {
      file.writeAsBytesSync(Uint8List(_limit));
      for (final size in [_limit + 1, _limit]) {
        final handle = _ChangingHandle(size);
        await IOOverrides.runZoned(
          () => expectLater(pickGeoFile(android: false), rejected),
          createFile: (_) => _ChangingFile(file, handle),
        );
        expect(handle.requested, size == _limit ? _limit : 0);
        expect(handle.closed, isTrue);
      }
    },
  );

  test(
    'Android accepts only bounded raw bytes and hides provider details',
    () async {
      Object? result = Uint8List.fromList([0xff, 0, 0x0d, 0x0a]);
      messenger.setMockMethodCallHandler(_android, (call) async {
        expect(call.method, 'pickGeo');
        expect(call.arguments, isNull);
        if (result == null) {
          throw PlatformException(code: 'private', message: file.path);
        }
        return result;
      });
      expect(await pickGeoFile(android: true), result);
      for (result in <Object?>[
        Uint8List(0),
        Uint8List(_limit + 1),
        'private',
        null,
      ]) {
        await expectLater(pickGeoFile(android: true), rejected);
      }
    },
  );
}
