import 'dart:async';
import 'dart:io';

/// Owns one bundled daemon. Only its private stdin pipe controls shutdown.
class LinuxConsole {
  LinuxConsole()
    : this.forTesting(
        executable: Platform.resolvedExecutable,
        launch: Process.start,
        isLinux: Platform.isLinux,
      );

  LinuxConsole.forTesting({
    required this._executable,
    required this._launch,
    this._isLinux = true,
    Future<int> Function(String)? mode,
    this._startupTimeout = const Duration(seconds: 10),
    this._stopTimeout = const Duration(seconds: 8),
  }) : _mode = mode ?? _fileMode;

  final String _executable;
  final Future<Process> Function(String, List<String>) _launch;
  final bool _isLinux;
  final Future<int> Function(String) _mode;
  final Duration _startupTimeout;
  final Duration _stopTimeout;
  _Session? _session;

  bool get active => _session != null;
  bool get stopping => _session?.stopping == true;
  bool _exitFailed = false;
  bool get exitFailed => _exitFailed;

  static Future<int> _fileMode(String path) async =>
      (await FileStat.stat(path)).mode;

  Future<void> start({required String tokenFile}) async {
    if (!_isLinux ||
        !_executable.startsWith('/') ||
        !tokenFile.startsWith('/') ||
        tokenFile.contains('\x00')) {
      throw const FormatException(
        'Проверьте установку Velum для Linux и путь к токену.',
      );
    }
    final current = _session;
    if (current != null) {
      if (current.stopping || current.tokenFile != tokenFile) {
        throw const FormatException('Дождитесь остановки локального прокси.');
      }
      return current.started;
    }

    _exitFailed = false;
    final session = _session = _Session(tokenFile);
    session.started = _start(session);
    return session.started;
  }

  Future<void> _start(_Session session) async {
    // Keep ownership even when the OS finishes spawning after cancellation.
    unawaited(_spawn(session));
    final ready = await session.ready.future.timeout(
      _startupTimeout,
      onTimeout: () => false,
    );
    if (ready && !session.stopping && _session == session) return;

    final cancelled = session.stopping;
    await _stop(session);
    if (cancelled) {
      throw const FormatException('Запуск локального прокси отменён.');
    }
    throw const FormatException(
      'Локальный прокси не запустился. Проверьте комплектность приложения и доступность порта.',
    );
  }

  Future<void> _spawn(_Session session) async {
    final bin = '${_executable.substring(0, _executable.lastIndexOf('/'))}/bin';
    Process? child;
    try {
      if (await FileSystemEntity.type(bin, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
      for (final name in ['velumd', 'sing-box', 'xray']) {
        final path = '$bin/$name';
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
          return;
        }
        final mode = await _mode(path);
        // Require a regular executable without setuid or setgid bits.
        if (mode & 0xfc00 != 0x8000 || mode & 0x49 == 0) return;
      }
      if (session.stopping) return;
      child = await _launch('$bin/velumd', [
        '--gui-stdin',
        '--token-file',
        session.tokenFile,
        '--core',
        '$bin/sing-box',
        '--xray',
        '$bin/xray',
      ]);
    } catch (_) {
      // Process and filesystem exceptions can contain private paths.
      return;
    } finally {
      // A launch that did not produce a process has no exit callback.
      if (child == null) _finish(session);
    }
    session.attach(child);
    try {
      final code = await child.exitCode;
      _exitFailed = session.announced && code != 0;
    } catch (_) {
      // Retain ownership if the OS could not confirm exit.
      session.cancel();
      return;
    }
    _finish(session);
  }

  void _finish(_Session session) {
    if (_session == session) _session = null;
    session.release();
    session.done.complete(_exitFailed);
  }

  Future<void> stop() async {
    final current = _session;
    if (current != null) {
      await _stop(current);
    } else if (_exitFailed) {
      throw _shutdownError;
    }
  }

  static const _shutdownError = FormatException(
    'Локальный процесс Velum завершился с ошибкой. Остановка прокси не подтверждена.',
  );

  Future<void> _stop(_Session session) async {
    session.cancel();
    try {
      if (await session.done.future.timeout(_stopTimeout)) throw _shutdownError;
    } on TimeoutException {
      throw const FormatException(
        'Локальный прокси ещё не завершился. Повторите остановку.',
      );
    }
  }
}

class _Session {
  _Session(this.tokenFile);
  final String tokenFile;
  late final Future<void> started;
  final ready = Completer<bool>();
  final done = Completer<bool>();
  bool announced = false;
  bool stopping = false;
  Process? _child;

  void signal(bool value) {
    if (!ready.isCompleted) ready.complete(value);
  }

  void attach(Process child) {
    _child = child;
    // Match bytes incrementally so an unterminated line cannot grow a buffer.
    const expected = 'Velum GUI proxy ready\n';
    var offset = 0;
    child.stdout.listen(
      (chunk) {
        if (ready.isCompleted) return;
        for (final byte in chunk) {
          if (byte != expected.codeUnitAt(offset++)) {
            signal(false);
            return;
          }
          if (offset == expected.length) {
            announced = true;
            signal(true);
            return;
          }
        }
      },
      onDone: () => signal(false),
      onError: (Object _) => signal(false),
    );
    child.stderr.listen((_) {}, onError: (Object _) {});
    if (stopping) release();
  }

  void cancel() {
    if (stopping) return;
    stopping = true;
    release();
  }

  void release() {
    signal(false);
    final child = _child;
    _child = null;
    if (child != null) unawaited(_close(child));
  }

  Future<void> _close(Process child) async {
    try {
      await child.stdin.close();
    } catch (_) {
      // A broken pipe does not establish process exit. Wait for exitCode.
    }
  }
}
