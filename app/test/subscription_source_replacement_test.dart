import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

const _old = 'https://old.invalid/secret-old';
const _next = 'https://next.invalid/secret-new?key=secret-token';
const _other = 'https://other.invalid/secret-other';
const _custom = 'secret-client/1';
const _uuid = '00000000-0000-4000-8000-000000000001';

String _row(int i) =>
    'vless://$_uuid@node-$i.invalid:443?type=tcp&security=tls&sni=edge-$i.invalid#Private-$i';

class _Feed extends SubscriptionHttp {
  _Feed(super.body, super.requests, this.urls, this.failTransport);

  final List<String> urls;
  final bool failTransport;

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    urls.add(url.toString());
    if (failTransport) throw SocketException('$_custom $url ${_row(7)}');
    return super.getUrl(Uri.parse(subscriptionTestUrl));
  }
}

void main() {
  late VelumClient client;
  late Subscription source;
  late File saved;
  final urls = <String>[];
  final agents = <String>[];
  final forgotten = <String>[];
  late bool Function() onForget;
  late String body;
  late bool failTransport;

  Future<T> serve<T>(Future<T> Function() action) => HttpOverrides.runZoned(
    action,
    createHttpClient: (_) => _Feed(body, agents, urls, failTransport),
  );

  void expectPrivate(Object value) {
    for (final marker in [
      'secret-',
      'https://',
      'vless://',
      _uuid,
      'Private-',
      '.invalid',
    ]) {
      expect(value.toString(), isNot(contains(marker)));
    }
  }

  Future<void> rejected<T>(Future<T> Function() action) async {
    final before = await saved.readAsString();
    final feeds = client.subscriptions.map((s) => s.toJson()).toList();
    final rows = client.profiles.map((p) => p.toJson()).toList();
    final selected = client.selected;
    try {
      await serve(action);
      fail('Expected the replacement to be rejected');
    } on FormatException catch (error) {
      expect(error.message, isNotEmpty);
      expectPrivate(error);
    }
    expect(client.subscriptions.map((s) => s.toJson()), feeds);
    expect(client.profiles.map((p) => p.toJson()), rows);
    expect(client.selected, selected);
    expect(await saved.readAsString(), before);
  }

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('velum-replace-');
    addTearDown(() => directory.delete(recursive: true));
    saved = File('${directory.path}/profiles.json');
    forgotten.clear();
    onForget = () => true;
    client = VelumClient.android(
      directory: directory,
      request: (method, body) async {
        expect(method, 'forgetSource');
        final marker = sha256.convert(utf8.encode(source.id)).toString();
        expect(body, {'source': marker.substring(0, 16)});
        forgotten.add(source.id);
        return {'forgotten': onForget()};
      },
    )..state = 'disconnected';
    addTearDown(client.dispose);
    failTransport = false;
    await serve(() async {
      body = _row(1);
      await client.importText(_old, userAgent: _custom);
      body = _row(2);
      await client.importText(_other);
      await client.importText(_row(3));
    });
    await client.select(1);
    await client.rename(1, 'Keep me');
    await client.toggleFavorite(1);
    await client.configureSubscription(
      client.subscriptions.first.id,
      autoUpdate: true,
      intervalMinutes: 45,
    );
    source = client.subscriptions.first;
    urls.clear();
    agents.clear();
    body = '${_row(7)}\n${_row(8)}';
  });

  tearDown(() {
    expectPrivate([client.logs, client.message, client.lastImportSummary]);
  });

  test(
    'approval alone commits the reviewed rows and a fresh provider identity',
    () async {
      // The previous provider required a custom agent and Xray query.
      client.subscriptions[0] = source.copyWith(fullXray: true);
      await client.configureSubscription(source.id, intervalMinutes: 45);
      source = client.subscriptions.first;
      final before = await saved.readAsString();
      final rows = client.profiles.map((p) => p.toJson()).toList();
      final other = client.subscriptions.last.toJson();
      final selected = client.profiles[client.selected].id;
      final review = await serve(
        () => client.previewSubscriptionReplacement(source, _next),
      );
      expect((review.current, review.received, review.imported), (1, 2, 2));
      expect(review.format, SubscriptionFormat.links);
      expectPrivate(review);
      expect(client.subscriptions.first, same(source));
      expect(client.subscriptions.first.url, _old);
      expect(client.profiles.map((p) => p.toJson()), rows);
      expect(await saved.readAsString(), before);
      body = _row(9);
      expect(forgotten, isEmpty);
      await serve(review.apply);
      expect(forgotten, [source.id]);
      expect(urls, [_next]);
      expect(agents, ['Velum/0.2']);
      final id = 'sub-${stableId(_next)}';
      final replacement = client.subscriptions.singleWhere((s) => s.id == id);
      expect(replacement.url, _next);
      expect(replacement.autoUpdate, isTrue);
      expect(replacement.intervalMinutes, 45);
      expect(replacement.userAgent, agents.single);
      expect(replacement.fullXray, isFalse);
      expect(client.subscriptions, hasLength(2));
      expect(
        client.subscriptions.singleWhere((s) => s.url == _other).toJson(),
        other,
      );
      expect(
        client.profiles.where((p) => p.subscriptionId == id).map((p) => p.uri),
        [_row(7), _row(8)],
      );
      expect(
        client.profiles
            .where((p) => p.subscriptionId != id)
            .map((p) => p.toJson()),
        rows.skip(1),
      );
      expect(client.profiles[client.selected].id, selected);
      final after = await saved.readAsString();
      expect(after, contains(_next));
      expect(after, contains(_row(7)));
      expect(after, isNot(contains(_old)));
      expect(after, isNot(contains(_custom)));
      await rejected(review.apply);
    },
  );

  test('existing and unsafe sources are rejected before any request', () async {
    for (final url in [
      _old,
      _other,
      '',
      'http://next.invalid/secret-new',
      'https://user:secret-pass@next.invalid/',
    ]) {
      await rejected(() => client.previewSubscriptionReplacement(source, url));
    }
    expect(urls, isEmpty);
  });

  test(
    'empty response and transport details never reach saved state or errors',
    () async {
      body = '';
      await rejected(
        () => client.previewSubscriptionReplacement(source, _next),
      );
      failTransport = true;
      await rejected(
        () => client.previewSubscriptionReplacement(source, _next),
      );
      expect(urls, [_next, _next]);
    },
  );

  test('a failed native reset keeps the reviewed source intact', () async {
    final review = await serve(
      () => client.previewSubscriptionReplacement(source, _next),
    );
    onForget = () => false;
    await rejected(review.apply);
    expect(forgotten, [source.id]);
    expect(client.subscriptions.first, same(source));
  });

  test('a VPN start during the native reset cancels replacement', () async {
    final review = await serve(
      () => client.previewSubscriptionReplacement(source, _next),
    );
    onForget = () {
      client.state = 'running';
      return true;
    };
    await rejected(review.apply);
    expect(forgotten, [source.id]);
    expect(client.subscriptions.first, same(source));
  });

  test('approval of a different URL does not transfer auto-connect', () async {
    await client.select(0);
    await client.saveSettings({'autoConnect': true});
    final review = await serve(
      () => client.previewSubscriptionReplacement(source, _next),
    );
    expect(review.removalNotice, contains('Автоподключение'));
    expect(client.settings['autoConnect'], isTrue);
    await review.apply();
    expect(forgotten, [source.id]);
    expect(client.profiles[client.selected].uri, _row(7));
    expect(client.settings['autoConnect'], isFalse);
  });

  test('discarding the replacement keeps the old feed', () async {
    final review = await serve(
      () => client.previewSubscriptionReplacement(source, _next),
    );
    review.discard();
    await rejected(review.apply);
    expect(forgotten, isEmpty);
    expect(client.subscriptions.first, same(source));
  });

  test('a settings edit expires the pending replacement', () async {
    final review = await serve(
      () => client.previewSubscriptionReplacement(source, _next),
    );
    await client.configureSubscription(source.id, intervalMinutes: 90);
    await rejected(review.apply);
    expect(client.subscriptions.first.intervalMinutes, 90);
  });

  test(
    'an edit queued behind an approved replacement cannot claim success',
    () async {
      final review = await serve(
        () => client.previewSubscriptionReplacement(source, _next),
      );
      final applied = review.apply();
      final stale = client.configureSubscription(
        source.id,
        intervalMinutes: 720,
        autoUpdate: false,
        userAgent: 'Private-old',
      );
      await Future.wait([
        applied,
        expectLater(stale, throwsA(isA<FormatException>())),
      ]);
      final replacement = client.subscriptions.singleWhere(
        (s) => s.url == _next,
      );
      expect(replacement.autoUpdate, isTrue);
      expect(replacement.intervalMinutes, 45);
      expect(replacement.userAgent, 'Velum/0.2');
      expect(await saved.readAsString(), isNot(contains('Private-old')));
    },
  );

  test(
    'a stale form cannot overwrite another queued schedule for the same ID',
    () async {
      final first = client.configureSubscription(
        source.id,
        intervalMinutes: 90,
      );
      final stale = client.configureSubscription(
        source.id,
        intervalMinutes: 360,
      );
      await Future.wait([
        first,
        expectLater(stale, throwsA(isA<FormatException>())),
      ]);
      expect(client.subscriptions.first.intervalMinutes, 90);
      await client.configureSubscription(source.id, intervalMinutes: 720);
      expect(client.subscriptions.first.intervalMinutes, 720);
    },
  );

  test(
    'a destination imported while reviewing cannot be overwritten',
    () async {
      final review = await serve(
        () => client.previewSubscriptionReplacement(source, _next),
      );
      body = _row(9);
      await serve(() => client.importText(_next));
      await rejected(review.apply);
    },
  );

  test('an active source cannot be replaced after preview', () async {
    final review = await serve(
      () => client.previewSubscriptionReplacement(source, _next),
    );
    await client.select(0);
    client.state = 'running';
    client.status['activeProfile'] = client.profiles.first.fingerprint;
    await rejected(review.apply);
  });
}
