import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/android_release.dart';
import 'package:velum/android_update_http.dart';

const _asset =
    'https://github.com/ALEZOEX/Velum/releases/download/'
    'v0.1.0-alpha.6/velum-android-arm64-v8a-alpha.6.apk';
const _cdn = 'https://release-assets.githubusercontent.com/path?sig=example';
const _digest =
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';

class _Headers extends Fake implements HttpHeaders {
  final values = <String, String>{};
  @override
  String? value(String name) => values[name.toLowerCase()];
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name.toLowerCase()] = value.toString();
  }
}

class _Reply extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Reply({
    this.statusCode = 200,
    this.contentLength = -1,
    String? location,
    Stream<List<int>>? data,
  }) : super(
         data ??
             Stream.fromIterable([
               [97],
               [98, 99],
             ]),
       ) {
    if (location != null) headers.set('location', location);
  }
  @override
  final int statusCode;
  @override
  final int contentLength;
  @override
  final _Headers headers = _Headers();
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.reply);
  final _Reply reply;
  @override
  final _Headers headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  Future<HttpClientResponse> close() async => reply;
}

class _Client extends Fake implements HttpClient {
  _Client(this.replies);
  final List<_Reply> replies;
  final urls = <String>[];
  final requests = <_Request>[];
  bool closed = false;
  Completer<HttpClientRequest>? pending;
  @override
  String? userAgent;
  @override
  bool autoUncompress = true;
  @override
  Duration? connectionTimeout;
  @override
  String Function(Uri)? findProxy;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    urls.add(url.toString());
    if (pending != null) return pending!.future;
    final request = _Request(replies.removeAt(0));
    requests.add(request);
    return request;
  }

  @override
  void close({bool force = false}) => closed = force;

  Future<T> run<T>(Future<T> Function() work) =>
      HttpOverrides.runZoned(work, createHttpClient: (_) => this);
}

void main() {
  late Directory dir;
  late AndroidUpdateHttp update;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('velum-update-');
    update = AndroidUpdateHttp();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> download(
    _Client client, {
    String url = _asset,
    int size = 3,
    String digest = _digest,
    Future<bool> Function()? allowed,
    void Function(int)? progress,
    Directory? destination,
  }) => client.run(
    () => update.download(
      url: Uri.parse(url),
      sha256: digest,
      size: size,
      directory: destination ?? dir,
      onProgress: progress ?? (_) {},
      canContinue: allowed ?? () async => true,
    ),
  );

  test(
    'ordinary alpha remains visible behind Linux and preview releases',
    () async {
      Map<String, Object> apk(String url) => {
        'name': url.split('/').last,
        'browser_download_url': url,
        'digest': 'sha256:$_digest',
        'size': 3,
        'state': 'uploaded',
      };
      final entries = [
        for (var i = 30; i > 6; i--)
          {
            'tag_name': i.isEven
                ? 'linux-v0.1.0-alpha.6-preview.$i'
                : 'android-v0.1.0-alpha.7-preview.$i',
            'draft': false,
            'prerelease': true,
            'assets': [
              if (i.isOdd)
                apk(
                  _asset
                      .replaceFirst(
                        'v0.1.0-alpha.6',
                        'android-v0.1.0-alpha.7-preview.$i',
                      )
                      .replaceFirst('alpha.6.apk', 'alpha.7-preview.$i.apk'),
                ),
            ],
          },
        {
          'tag_name': 'v0.1.0-alpha.6',
          'draft': false,
          'prerelease': true,
          'assets': [apk(_asset)],
        },
      ];
      final client = _Client([
        _Reply(data: Stream.value(utf8.encode(jsonEncode(entries)))),
      ]);
      final body = await client.run(update.releases);
      expect(client.urls.single, endsWith('?per_page=100'));
      AndroidRelease? select(String installed) => newestAndroidRelease(
        body,
        installedVersion: installed,
        abi: 'arm64-v8a',
        strict: true,
      );
      expect(select('0.1.0-alpha.5')?.url.toString(), _asset);
      expect(
        select('0.1.0-alpha.6-preview.1')?.version,
        '0.1.0-alpha.7-preview.29',
      );
      expect(select('0.0.9'), isNull);
    },
  );

  test('a full page without a match cannot confirm a successful check', () {
    final body = jsonEncode(
      List.generate(100, (i) => {'tag_name': 'linux-$i'}),
    );
    expect(
      () => newestAndroidRelease(
        body,
        installedVersion: '0.1.0',
        abi: 'arm64-v8a',
        strict: true,
      ),
      throwsA(isA<AndroidReleasePageFull>()),
    );
  });

  final fails = throwsA(isA<HttpException>());

  test('catalog uses a fixed endpoint and strict UTF-8', () async {
    final client = _Client([_Reply(data: Stream.value(utf8.encode('Ж')))]);
    expect(await client.run(update.releases), 'Ж');
    expect(client.urls, [
      'https://api.github.com/repos/ALEZOEX/Velum/releases?per_page=100',
    ]);
    expect(client.closed, isTrue);
    for (final reply in [
      _Reply(statusCode: 302, location: _cdn),
      _Reply(statusCode: 206),
      _Reply(data: Stream.value([255])),
      _Reply(contentLength: 4194305),
      _Reply(data: Stream.value(Uint8List(4194305))),
    ]) {
      final bad = _Client([reply]);
      await expectLater(bad.run(update.releases), fails);
      expect(bad.urls, hasLength(1));
      expect(bad.closed, isTrue);
    }
  });

  test('one CDN redirect, identity encoding and no credentials', () async {
    final client = _Client([
      _Reply(statusCode: 302, location: _cdn),
      _Reply(contentLength: 3),
    ]);
    final progress = <int>[];
    await download(client, progress: progress.add);
    expect(client.urls, [_asset, _cdn]);
    expect(client.userAgent, 'Velum');
    expect(client.autoUncompress, isFalse);
    for (final request in client.requests) {
      expect(request.followRedirects, isFalse);
      expect(request.headers.values, {'accept-encoding': 'identity'});
    }
    expect(client.closed, isTrue);
    expect(progress.last, 3);
    final apk = File.fromUri(dir.uri.resolve('candidate.apk'));
    expect(dir.listSync().single.path, apk.path);
    expect(apk.readAsStringSync(), 'abc');
  });

  test('downloads only the canonical preview split through the same CDN', () async {
    const url =
        'https://github.com/ALEZOEX/Velum/releases/download/'
        'android-v0.1.0-alpha.6-preview.11/velum-android-arm64-v8a-alpha.6-preview.11.apk';
    final client = _Client([
      _Reply(statusCode: 302, location: _cdn),
      _Reply(contentLength: 3),
    ]);
    await expectLater(
      download(client, url: url.replaceFirst('android-v', 'v')),
      fails,
    );
    expect(client.urls, isEmpty);
    await download(client, url: url);
    expect(client.urls, [url, _cdn]);
    expect(
      File.fromUri(dir.uri.resolve('candidate.apk')).readAsStringSync(),
      'abc',
    );
  });

  test('rejects invalid metadata before sending any request', () async {
    final client = _Client([]);
    await expectLater(download(client, url: '$_asset?token=fake'), fails);
    await expectLater(download(client, digest: 'bad'), fails);
    await expectLater(download(client, size: 160 * 1024 * 1024 + 1), fails);
    await expectLater(download(client, allowed: () async => false), fails);
    expect(client.urls, isEmpty);
    expect(dir.listSync(), isEmpty);
  });

  test(
    'redirects must be absolute, HTTPS, credential-free and single-hop',
    () async {
      for (final target in [
        'http://release-assets.githubusercontent.com/path',
        'https://release-assets.githubusercontent.com.other.invalid/path',
        'https://release-assets.githubusercontent.com:8080/path',
        'https://user@release-assets.githubusercontent.com/path',
        '$_cdn#fragment',
        '/path',
        '$_cdn\n',
      ]) {
        final client = _Client([_Reply(statusCode: 302, location: target)]);
        await expectLater(download(client), fails);
        expect(client.urls, [_asset]);
      }
      final client = _Client(
        List.generate(2, (_) => _Reply(statusCode: 302, location: _cdn)),
      );
      await expectLater(download(client), fails);
      expect(client.urls, [_asset, _cdn]);
      expect(dir.listSync(), isEmpty);
    },
  );

  test('invalid responses and lost permission never publish a file', () async {
    for (final reply in [
      _Reply(statusCode: 206),
      _Reply(contentLength: 4),
      _Reply()..headers.set('content-range', 'bytes 0-2/4'),
      _Reply()..headers.set('content-encoding', 'gzip'),
      _Reply(data: Stream.value([97, 98])),
      _Reply(data: Stream.value([97, 98, 99, 100])),
      _Reply(data: Stream.value([97, 98, 100])),
    ]) {
      final client = _Client([reply]);
      await expectLater(download(client), fails);
      expect(client.closed, isTrue);
      expect(dir.listSync(), isEmpty);
    }
    var checks = 0;
    await expectLater(
      download(_Client([_Reply()]), allowed: () async => ++checks == 1),
      fails,
    );
    expect(checks, 2);
    expect(dir.listSync(), isEmpty);
  });

  test(
    'cancellation interrupts connection setup and strips signed URLs',
    () async {
      final client = _Client([])..pending = Completer<HttpClientRequest>();
      final result = client.run(update.releases);
      await Future<void>.delayed(Duration.zero);
      expect(client.urls, hasLength(1));
      update.cancel();
      await expectLater(result.timeout(const Duration(seconds: 2)), fails);
      expect(client.closed, isTrue);
      client.pending!.completeError(const HttpException(_cdn));
      final body = Stream<List<int>>.error(const HttpException(_cdn));
      final broken = _Client([_Reply(data: body)]);
      await expectLater(
        download(broken),
        throwsA(
          isA<HttpException>().having(
            (e) => e.toString(),
            'message',
            isNot(contains('sig=example')),
          ),
        ),
      );
      expect(dir.listSync(), isEmpty);
    },
  );

  test('cancel interrupts stalled redirect cleanup and allows retry', () async {
    final cancelling = Completer<void>();
    final cleanup = Completer<void>();
    final body = StreamController<List<int>>(
      onCancel: () {
        cancelling.complete();
        return cleanup.future;
      },
    );
    final client = _Client([
      _Reply(statusCode: 302, location: _cdn, data: body.stream),
    ]);
    final result = download(client);
    try {
      await cancelling.future;
      update.cancel();
      await expectLater(result.timeout(const Duration(seconds: 2)), fails);
      expect(client.urls, [_asset]);
      expect(client.closed, isTrue);
      expect(dir.listSync(), isEmpty);
      await download(_Client([_Reply()]));
    } finally {
      cleanup.complete();
      await body.close();
    }
  });

  test('polling cancels even a silent response', () async {
    final body = StreamController<List<int>>();
    final client = _Client([_Reply(data: body.stream)]);
    var checks = 0;
    await expectLater(
      download(
        client,
        allowed: () async => ++checks == 1,
      ).timeout(const Duration(seconds: 4)),
      fails,
    );
    expect(checks, 2);
    expect(body.hasListener, isFalse);
    expect(client.closed, isTrue);
    expect(dir.listSync(), isEmpty);
    await body.close();
  });

  test(
    'explicit cancellation prevents publication and permits retry',
    () async {
      final client = _Client([_Reply()]);
      await expectLater(
        download(client, progress: (_) => update.cancel()),
        fails,
      );
      expect(client.closed, isTrue);
      expect(dir.listSync(), isEmpty);
      await download(_Client([_Reply()]));
    },
  );

  test('leaves existing files and symlinks untouched', () async {
    final sentinel = File.fromUri(dir.uri.resolve('original'))
      ..writeAsStringSync('keep');
    for (final name in ['candidate.part', 'candidate.apk']) {
      final path = dir.uri.resolve(name).toFilePath();
      final link = Link(path)..createSync(sentinel.path);
      await expectLater(download(_Client([_Reply()])), fails);
      expect(link.targetSync(), sentinel.path);
      link.deleteSync();
      final file = File(path)..writeAsStringSync('old');
      await expectLater(download(_Client([_Reply()])), fails);
      expect(file.readAsStringSync(), 'old');
      file.deleteSync();
    }
    final alias = Link.fromUri(dir.uri.resolve('alias'))..createSync(dir.path);
    await expectLater(
      download(_Client([_Reply()]), destination: Directory(alias.path)),
      fails,
    );
    expect(sentinel.readAsStringSync(), 'keep');
  });
}
