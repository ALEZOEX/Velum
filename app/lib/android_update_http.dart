import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'android_release.dart';

const _maxCatalog = 4 * 1024 * 1024;
const _idle = Duration(seconds: 20);
const _poll = Duration(seconds: 1);

Never _fail() => throw const HttpException('Android update failed');

class AndroidUpdateHttp {
  _Transfer? _active;

  void cancel() => _active?.stop();

  Future<T> _run<T>(Duration limit, Future<T> Function(_Transfer) work) async {
    if (_active != null) _fail();
    final transfer = _active = _Transfer();
    final deadline = Timer(limit, transfer.stop);
    try {
      return await work(transfer);
    } catch (_) {
      // Transport errors can include the signed CDN URL.
      _fail();
    } finally {
      deadline.cancel();
      transfer.stop();
      _active = null;
    }
  }

  Future<String> releases() =>
      _run(const Duration(seconds: 30), (transfer) async {
        final response = await transfer.get(
          Uri.https('api.github.com', '/repos/ALEZOEX/Velum/releases', {
            'per_page': androidReleasePageSize.toString(),
          }),
        );
        final bytes = BytesBuilder(copy: false);
        await transfer.read(response, _maxCatalog, bytes.add);
        return utf8.decode(bytes.takeBytes());
      });

  /// The caller owns an empty private directory for this operation.
  Future<void> download({
    required Uri url,
    required String sha256,
    required int size,
    required Directory directory,
    required void Function(int received) onProgress,
    required Future<bool> Function() canContinue,
  }) => _run(const Duration(minutes: 15), (transfer) async {
    if (!isValidAndroidUpdateUrl(url) ||
        size <= 0 ||
        size > 160 * 1024 * 1024 ||
        !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(sha256)) {
      _fail();
    }
    await transfer.check(canContinue);
    final part = File.fromUri(directory.uri.resolve('candidate.part'));
    final apk = File.fromUri(directory.uri.resolve('candidate.apk'));
    void checkPaths() {
      transfer.ensureActive();
      if (FileSystemEntity.typeSync(part.parent.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          FileSystemEntity.typeSync(apk.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        _fail();
      }
    }

    checkPaths();
    part.createSync(exclusive: true);
    Future<void>? checking;
    final timer = Timer.periodic(_poll, (_) {
      checking ??= transfer
          .check(canContinue)
          .catchError((Object _) {
            transfer.stop();
          })
          .whenComplete(() => checking = null);
    });
    try {
      final output = _DigestSink();
      final hash = crypto.sha256.startChunkedConversion(output);
      final progress = Stopwatch()..start();
      var received = 0;
      final file = part.openSync(mode: FileMode.writeOnly);
      try {
        final response = await transfer.get(url, allowAssetRedirect: true);
        await transfer.read(response, size, (chunk) async {
          hash.add(chunk);
          await file.writeFrom(chunk);
          transfer.ensureActive();
          received += chunk.length;
          if (progress.elapsedMilliseconds >= 200 || received == size) {
            onProgress(received);
            progress.reset();
          }
        }, exact: true);
      } finally {
        hash.close();
        await file.close();
      }
      if (output.value != sha256.toLowerCase()) _fail();
      timer.cancel();
      await checking;
      await transfer.check(canContinue);
      checkPaths();
      if (FileSystemEntity.typeSync(part.path, followLinks: false) !=
          FileSystemEntityType.file) {
        _fail();
      }
      part.renameSync(apk.path);
    } finally {
      timer.cancel();
      if (FileSystemEntity.typeSync(part.parent.path, followLinks: false) ==
              FileSystemEntityType.directory &&
          FileSystemEntity.typeSync(part.path, followLinks: false) ==
              FileSystemEntityType.file) {
        part.deleteSync();
      }
    }
  });
}

class _DigestSink implements Sink<crypto.Digest> {
  late final String value;
  @override
  void add(crypto.Digest data) => value = data.toString();
  @override
  void close() {}
}

class _Transfer {
  final _client = HttpClient()
    ..connectionTimeout = _idle
    ..autoUncompress = false
    ..userAgent = 'Velum';
  final _stopped = Completer<void>();
  StreamIterator<List<int>>? _reader;

  void stop() {
    if (_stopped.isCompleted) return;
    _stopped.complete();
    _client.close(force: true);
    _reader?.cancel().ignore();
  }

  void ensureActive() {
    if (_stopped.isCompleted) _fail();
  }

  Future<T> _wait<T>(Future<T> task) =>
      Future.any([task, _stopped.future.then<T>((_) => _fail())])
          .timeout(_idle);

  Future<void> check(Future<bool> Function() allowed) async {
    ensureActive();
    if (!await allowed().timeout(_poll)) _fail();
    ensureActive();
  }

  Future<HttpClientResponse> get(
    Uri uri, {
    bool allowAssetRedirect = false,
  }) async {
    ensureActive();
    final request = await _wait(_client.getUrl(uri));
    ensureActive();
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await _wait(request.close());
    ensureActive();
    if (response.statusCode == HttpStatus.ok) return response;
    if (!allowAssetRedirect ||
        !const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
      _fail();
    }
    const host = 'release-assets.githubusercontent.com';
    final location = response.headers.value(HttpHeaders.locationHeader);
    if (location == null ||
        !location.startsWith('https://$host/') ||
        location.contains(RegExp(r'[\x00-\x20\x7f\\]'))) {
      _fail();
    }
    final target = Uri.parse(location);
    if (target.authority != host || target.hasFragment) _fail();
    await _wait(response.listen(null).cancel());
    return get(target);
  }

  Future<void> read(
    HttpClientResponse response,
    int limit,
    FutureOr<void> Function(List<int>) accept, {
    bool exact = false,
  }) async {
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    final length = response.contentLength;
    if ((encoding != null && encoding.toLowerCase() != 'identity') ||
        response.headers.value(HttpHeaders.contentRangeHeader) != null ||
        length > limit ||
        (exact && length >= 0 && length != limit)) {
      _fail();
    }
    final reader = _reader = StreamIterator(response.timeout(_idle));
    var total = 0;
    try {
      while (await reader.moveNext()) {
        ensureActive();
        total += reader.current.length;
        if (total > limit) _fail();
        await accept(reader.current);
      }
      ensureActive();
      if ((exact && total != limit) || (length >= 0 && total != length)) {
        _fail();
      }
    } finally {
      _reader = null;
      await reader.cancel();
    }
  }
}
