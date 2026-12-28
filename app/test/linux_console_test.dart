import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/linux_console.dart';

class _Input extends Fake implements IOSink {
  _Input(this.onClose);
  final void Function() onClose;
  int closes = 0;

  @override
  Future<void> close() async {
    closes++;
    onClose();
  }
}

class _Child extends Fake implements Process {
  final output = StreamController<List<int>>();
  final errors = StreamController<List<int>>();
  final exit = Completer<int>();
  bool exitOnClose = true;
  int result = 0;

  @override
  late final _Input stdin = _Input(() {
    if (exitOnClose) finish();
  });
  @override
  Stream<List<int>> get stdout => output.stream;
  @override
  Stream<List<int>> get stderr => errors.stream;
  @override
  Future<int> get exitCode => exit.future;

  void finish() {
    if (exit.isCompleted) return;
    exit.complete(result);
    unawaited(output.close());
    unawaited(errors.close());
  }
}

void main() {
  group('LinuxConsole', _consoleTests, skip: !Platform.isLinux);
}

void _consoleTests() {
  const token = '/private file/secret';
  const ready = 'Velum GUI proxy ready\n';
  final failure = throwsA(
    isA<FormatException>().having(
      (e) => e.toString(),
      'public error',
      isNot(contains('secret')),
    ),
  );
  late Directory bundle;
  late String bin;
  late _Child child;
  late Completer<void> launching;
  late List<List<String>> calls;

  setUp(() {
    bundle = Directory.systemTemp.createTempSync('velum console ');
    bin = '${bundle.path}/bin';
    Directory(bin).createSync();
    for (final name in ['velumd', 'sing-box', 'xray']) {
      File('$bin/$name').createSync();
    }
    child = _Child();
    launching = Completer<void>();
    calls = [];
  });
  tearDown(() {
    child.finish();
    bundle.deleteSync(recursive: true);
  });

  LinuxConsole make({
    Future<Process> Function()? launch,
    int mode = 0x81ed,
    bool linux = true,
    Duration startup = const Duration(seconds: 5),
    Duration stop = const Duration(seconds: 5),
  }) => LinuxConsole.forTesting(
    executable: '${bundle.path}/velum',
    isLinux: linux,
    mode: (_) async => mode,
    launch: (path, args) async {
      calls.add([path, ...args]);
      if (!launching.isCompleted) launching.complete();
      if (launch != null) return launch();
      return child;
    },
    startupTimeout: startup,
    stopTimeout: stop,
  );

  test(
    'one bundled child, split exact handshake, stdin held until stop',
    () async {
      final console = make();
      final first = console.start(tokenFile: token);
      expect(console.active, isTrue);
      final second = console.start(tokenFile: token);
      child.errors.add([255]);
      child.output.add('Velum GUI '.codeUnits);
      child.output.add('proxy ready\nsecret'.codeUnits);
      await Future.wait([first, second]);
      await console.start(tokenFile: token);
      await expectLater(console.start(tokenFile: '/other'), failure);
      expect(calls, [
        [
          '$bin/velumd',
          '--gui-stdin',
          '--token-file',
          token,
          '--core',
          '$bin/sing-box',
          '--xray',
          '$bin/xray',
        ],
      ]);
      expect(child.output.hasListener, isTrue);
      expect(child.errors.hasListener, isTrue);
      expect(child.stdin.closes, 0);
      await Future.wait([console.stop(), console.stop()]);
      await console.stop();
      expect(child.stdin.closes, 1);
      expect(console.active, isFalse);
    },
  );

  test('rejects prefix, suffix, non-ASCII and missing final newline', () async {
    final console = make();
    for (final text in [
      'secret\n$ready',
      'Velum GUI proxy ready!\n',
      'ÿ$ready',
      ready.trim(),
    ]) {
      child = _Child();
      child.output.add(text.codeUnits);
      unawaited(child.output.close());
      await expectLater(console.start(tokenFile: token), failure);
      expect(child.stdin.closes, 1);
      expect(console.active, isFalse);
    }
  });

  test('late spawn after cancellation closes only that child', () async {
    final pending = Completer<Process>();
    final console = make(launch: () => pending.future);
    final cancelled = expectLater(console.start(tokenFile: token), failure);
    await launching.future;
    final stopped = console.stop();
    expect(console.active, isTrue);
    await expectLater(console.start(tokenFile: token), failure);
    child.output.add(ready.codeUnits);
    pending.complete(child);
    await Future.wait([cancelled, stopped]);
    expect(child.stdin.closes, 1);
    expect(console.active, isFalse);
  });

  test(
    'stop timeout retains ownership until exit, then permits relaunch',
    () async {
      final console = make(stop: Duration.zero);
      child.exitOnClose = false;
      child.output.add(ready.codeUnits);
      await console.start(tokenFile: token);
      await expectLater(console.stop(), failure);
      expect(console.active, isTrue);
      await expectLater(console.start(tokenFile: token), failure);
      child.finish();
      await child.exitCode;
      expect(console.active, isFalse);
      child = _Child();
      child.output.add(ready.codeUnits);
      await console.start(tokenFile: token);
      await console.stop();
      expect(calls, hasLength(2));
    },
  );

  test('nonzero shutdown after ready fails until a new launch', () async {
    final console = make();
    child.result = 1;
    child.output.add(ready.codeUnits);
    await console.start(tokenFile: token);
    await expectLater(console.stop(), failure);
    expect(console.active, isFalse);
    expect(console.exitFailed, isTrue);
    await expectLater(console.stop(), failure);
    expect(child.stdin.closes, 1);
    child = _Child();
    child.output.add(ready.codeUnits);
    await console.start(tokenFile: token);
    expect(console.exitFailed, isFalse);
    await console.stop();
  });

  test('late failed exit survives a stop timeout', () async {
    final console = make(stop: Duration.zero);
    child.exitOnClose = false;
    child.result = 1;
    child.output.add(ready.codeUnits);
    await console.start(tokenFile: token);
    await expectLater(console.stop(), failure);
    expect(console.stopping, isTrue);
    child.finish();
    await child.exitCode;
    expect(console.active, isFalse);
    expect(console.exitFailed, isTrue);
    await expectLater(console.stop(), failure);
  });

  test('early exit and launch exceptions never leak process details', () async {
    child.finish();
    final console = make();
    await expectLater(console.start(tokenFile: token), failure);
    expect(console.active, isFalse);
    final broken = make(
      launch: () => throw ProcessException('secret', [token]),
    );
    await expectLater(broken.start(tokenFile: token), failure);
    expect(broken.active, isFalse);
  });

  test('startup deadline cancels pending work', () async {
    final console = make(startup: Duration.zero);
    await expectLater(console.start(tokenFile: token), failure);
    expect(console.active, isFalse);
    expect(child.stdin.closes, calls.length);
  });

  test(
    'rejects non-Linux, relative token, unsafe modes and missing files',
    () async {
      await expectLater(make(linux: false).start(tokenFile: token), failure);
      await expectLater(make().start(tokenFile: 'relative'), failure);
      for (final mode in [0x81a4, 0x89ed, 0x85ed, 0x41ed]) {
        await expectLater(make(mode: mode).start(tokenFile: token), failure);
      }
      File('$bin/xray').deleteSync();
      await expectLater(make().start(tokenFile: token), failure);
      expect(calls, isEmpty);
    },
  );

  test('rejects symlinks in the bundle', () async {
    File('$bin/xray').deleteSync();
    Link('$bin/xray').createSync('$bin/velumd');
    await expectLater(make().start(tokenFile: token), failure);
    Link('$bin/xray').deleteSync();
    File('$bin/xray').createSync();
    Directory(bin).renameSync('$bin-real');
    Link(bin).createSync('$bin-real');
    await expectLater(make().start(tokenFile: token), failure);
    expect(calls, isEmpty);
  });
}
