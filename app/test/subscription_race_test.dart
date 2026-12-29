import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

const _url = 'https://feed.invalid/list';
final _rows = List.generate(
  188,
  (i) => 'trojan://synthetic@192.0.2.1:${1000 + i}#Server-$i',
);
final _full = _rows.join('\n');
final _short = _rows.take(2).join('\n');

class _Headers extends Fake implements HttpHeaders {
  String? agent;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    if (name == HttpHeaders.userAgentHeader) agent = value.toString();
  }

  @override
  String? value(String name) => null;
}

class _Response extends StreamView<List<int>>
    with Fake
    implements HttpClientResponse {
  _Response(String body) : super(Stream.value(utf8.encode(body)));
  @override
  int get statusCode => 200;
  @override
  final headers = _Headers();
}

typedef _Reply = FutureOr<String> Function(String url, String agent);

class _Request extends Fake implements HttpClientRequest {
  _Request(this.url, this.reply);
  final String url;
  final _Reply reply;
  @override
  bool followRedirects = true;
  @override
  final _Headers headers = _Headers();
  @override
  Future<HttpClientResponse> close() async {
    return _Response(await reply(url, headers.agent!));
  }
}

class _Http extends Fake implements HttpClient {
  @override
  bool autoUncompress = true;

  _Http(this.reply);
  final _Reply reply;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      _Request(url.toString(), reply);

  @override
  void close({bool force = false}) {}
}

Future<T> _route<T>(_Reply reply, Future<T> Function() action) =>
    HttpOverrides.runZoned(action, createHttpClient: (_) => _Http(reply));

Future<T> _serve<T>(
  FutureOr<String> body,
  Future<T> Function() action, {
  List<String>? requests,
}) => _route((url, agent) {
  expect(url, _url);
  requests?.add(agent);
  return body;
}, action);

void main() {
  late Directory directory;
  late VelumClient client;
  late String id;

  VelumClient open() => VelumClient.android(
    directory: directory,
    request: (method, _) async => method == 'forgetSource'
        ? {'forgotten': true}
        : {'state': 'disconnected'},
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-refresh-');
    addTearDown(() => directory.delete(recursive: true));
    client = open();
    addTearDown(client.dispose);
    await _serve(_full, () => client.importText(_url));
    id = client.subscriptions.single.id;
  });

  test('closing during a large refresh keeps saved rows intact', () async {
    final source = client.subscriptions.single;
    final path = File('${directory.path}/profiles.json');
    final before = await path.readAsString();
    final pending = _serve(
      _rows.reversed.join('\n'),
      () => client.updateSubscription(id),
    );
    await Future<void>.delayed(Duration.zero, client.dispose);
    await pending;
    expect(client.updatingSubscriptions, isEmpty);
    expect(client.subscriptions.single, same(source));
    expect(await path.readAsString(), before);
  });

  for (final all in [false, true]) {
    final action = all ? 'Refresh All' : 'Refresh';
    test('$action preserves 188 profiles until approval', () async {
      await client.select(187);
      await client.toggleFavorite(187);
      final chosen = client.profiles.last.id;
      final source = client.subscriptions.single;
      final requests = <String>[];
      final refresh = _serve(
        _short,
        all ? client.updateAllSubscriptions : () => client.updateSubscription(id),
        requests: requests,
      );
      if (all) {
        await refresh;
        expect(client.message, contains('Не удалось обновить подписок: 1'));
      } else {
        await expectLater(refresh, throwsFormatException);
      }
      expect(requests, hasLength(1));
      final restored = open();
      addTearDown(restored.dispose);
      await restored.initialize();
      for (final state in [client, restored]) {
        expect(state.profiles, hasLength(188));
        expect(state.profiles[state.selected].id, chosen);
        expect(state.profiles.last.favorite, isTrue);
        expect(state.subscriptions.single.lastUpdated, source.lastUpdated);
        expect(state.subscriptions.single.importSummary, source.importSummary);
        expect(state.subscriptions.single.error, contains('2 вместо 188'));
      }
      final review = await _serve(
        _short,
        () => client.previewSubscription(client.subscriptions.single),
      );
      expect(review.shrinks, isTrue);
      expect(client.profiles, hasLength(188));
      await review.apply();
      expect(client.profiles, hasLength(2));
      expect(client.subscriptions.single.error, isEmpty);
    });
  }

  test('Refresh All continues after rejecting a shorter reply', () async {
    const other = 'https://other.invalid/list';
    await _route((url, _) {
      expect(url, other);
      return _short;
    }, () => client.importText(other));
    final visited = <String>[];
    await _route((url, _) {
      visited.add(url);
      return url == _url ? _short : _rows.take(3).join('\n');
    }, client.updateAllSubscriptions);
    expect(visited, [_url, other]);
    expect(client.subscriptions.first.error, contains('2 вместо 188'));
    expect(client.subscriptions.last.error, isEmpty);
    expect(client.profiles.where((p) => p.subscriptionId == id), hasLength(188));
    expect(client.profiles.where((p) => p.subscriptionId != id), hasLength(3));
  });

  test(
    'a rejected refresh separates duplicates from a short provider reply',
    () async {
      final duplicatePairs = List.filled(94, _short).join('\n');
      final encoded = base64.encode(utf8.encode(duplicatePairs));
      final requests = <String>[];
      await expectLater(
        _serve(
          encoded,
          () => client.updateSubscription(id),
          requests: requests,
        ),
        throwsFormatException,
      );
      final restored = open();
      addTearDown(restored.dispose);
      await restored.initialize();
      for (final state in [client, restored]) {
        final sub = state.subscriptions.single;
        expect(sub.toJson()['declinedReply'], {
          'received': 188,
          'imported': 2,
          'format': 'encodedLinks',
        });
        expect(sub.importFormat, SubscriptionFormat.links);
        expect(
          sub.importSummary,
          'Импортировано 188 из 188. Пропущено дублей 0.',
        );
        expect(state.profiles, hasLength(188));
      }
      expect(requests, hasLength(1));
      await expectLater(
        _serve(_short, () => client.updateSubscription(id)),
        throwsFormatException,
      );
      expect(client.subscriptions.single.toJson()['declinedReply'], {
        'received': 2,
        'imported': 2,
        'format': 'links',
      });
      await expectLater(
        _serve('broken', () => client.updateSubscription(id)),
        throwsFormatException,
      );
      expect(
        client.subscriptions.single.toJson(),
        isNot(contains('declinedReply')),
      );
      expect(client.profiles, hasLength(188));
      final review = await _serve(
        _short,
        () => restored.previewSubscription(restored.subscriptions.single),
      );
      await review.apply();
      expect(
        restored.subscriptions.single.toJson(),
        isNot(contains('declinedReply')),
      );
      expect(restored.profiles, hasLength(2));
    },
  );

  test(
    'stale or malformed aggregate data never replaces saved profiles',
    () async {
      final path = File('${directory.path}/profiles.json');
      final document = jsonDecode(await path.readAsString()) as Map;
      final saved = (document['subscriptions'] as List).single as Map;
      const warning =
          'Обновление получило меньше серверов (2 вместо 188). '
          'Проверьте ответ подписки.';
      const summary = {'received': 188, 'imported': 2, 'format': 'xray'};
      for (final (error, raw) in [
        ('', summary),
        (warning, {...summary, 'format': 'private.invalid'}),
        (warning, {...summary, 'received': '188'}),
        (warning, {...summary, 'received': 501}),
        (warning, {...summary, 'received': 1}),
        (warning, {...summary, 'imported': 3}),
        (warning, null),
      ]) {
        saved['error'] = error;
        saved['declinedReply'] = raw;
        await path.writeAsString(jsonEncode(document));
        final restored = open();
        try {
          await restored.initialize();
          expect(restored.profiles, hasLength(188));
          expect(restored.subscriptions.single.error, error);
          expect(restored.subscriptions.single.declinedReply, isNull);
        } finally {
          restored.dispose();
        }
      }
    },
  );

  test('re-importing a shorter feed preserves the saved source and file', () async {
    final source = client.subscriptions.single;
    final path = File('${directory.path}/profiles.json');
    final before = await path.readAsString();
    await expectLater(
      _serve(_short, () => client.importText(_url, userAgent: 'Changed/1')),
      throwsA(isA<FormatException>().having(
        (error) => error.message,
        'message',
        contains('2 вместо 188'),
      )),
    );
    expect(client.subscriptions.single, same(source));
    expect(client.profiles, hasLength(188));
    expect(await path.readAsString(), before);
  });

  test('a background refresh cannot silently replace 188 profiles with two', () async {
    await client.configureSubscription(id, autoUpdate: true, intervalMinutes: 45);
    await client.select(187);
    await client.toggleFavorite(187);
    final chosen = client.profiles.last.id;
    final original = client.subscriptions.single;
    final due = original.lastUpdated!.add(const Duration(minutes: 45));
    final requests = <String>[];
    Future<void> check(int minute) => _serve(
      _short,
      () => client.checkSubscriptionUpdates(now: due.add(Duration(minutes: minute))),
      requests: requests,
    );
    await check(-1);
    expect(requests, isEmpty);
    await check(0);
    expect(requests, hasLength(1));
    expect(client.profiles, hasLength(188));
    expect(client.profiles[client.selected].id, chosen);
    expect(client.profiles.last.favorite, isTrue);
    final held = client.subscriptions.single;
    expect(held.error, contains('2 вместо 188'));
    expect(held.lastUpdated, original.lastUpdated);
    expect(held.importSummary, original.importSummary);
    final restored = open();
    addTearDown(restored.dispose);
    await restored.initialize();
    expect(restored.profiles, hasLength(188));
    expect(restored.profiles[restored.selected].id, chosen);
    expect(restored.subscriptions.single.error, held.error);
    await check(1);
    expect(requests, hasLength(1), reason: 'Do not poll every minute after a shorter reply');
    final review = await _serve(_short, () => client.previewSubscription(held));
    expect(review.shrinks, isTrue);
    await review.apply();
    expect(client.profiles, hasLength(2));
    expect(client.subscriptions.single.error, isEmpty);
  });

  test('a full scheduled response can restore two profiles to 188', () async {
    final initial = await _serve(
      _short,
      () => client.previewSubscription(client.subscriptions.single),
    );
    await initial.apply();
    await client.configureSubscription(id, autoUpdate: true);
    final before = client.subscriptions.single;
    await _serve(
      _full,
      () => client.checkSubscriptionUpdates(
        now: before.lastUpdated!.add(Duration(minutes: before.intervalMinutes)),
      ),
    );
    expect(client.profiles, hasLength(188));
    expect(client.subscriptions.single.autoUpdate, isTrue);
    expect(client.subscriptions.single.error, isEmpty);
  });

  Future<DateTime> schedule() async {
    await client.configureSubscription(
      id,
      autoUpdate: true,
      intervalMinutes: 15,
      userAgent: 'First/1',
    );
    return client.subscriptions.single.lastUpdated!.add(
      const Duration(minutes: 15),
    );
  }

  Future<({Completer<String> body, Future<void> pending})> holdRefresh(DateTime due) async {
    final started = Completer<(String, String)>();
    final body = Completer<String>();
    final pending = _route((url, agent) {
      started.complete((url, agent));
      return body.future;
    }, () => client.checkSubscriptionUpdates(now: due));
    await Future.any<void>([started.future.then((_) {}), pending]);
    expect(started.isCompleted, isTrue);
    expect(await started.future, (_url, 'First/1'));
    return (body: body, pending: pending);
  }

  for (final disable in [true, false]) {
    for (final fail in [true, false]) {
      final edit = disable ? 'disabling updates' : 'changing User-Agent';
      test('ignore scheduled ${fail ? 'failure' : 'data'} after $edit', () async {
        final due = await schedule();
        final (:body, :pending) = await holdRefresh(due);
        if (disable) {
          await client.configureSubscription(id, autoUpdate: false);
        } else {
          await client.configureSubscription(id, userAgent: 'Second/2');
        }
        final saved = client.subscriptions.single.toJson();
        if (fail) {
          body.completeError(const SocketException('offline'));
        } else {
          body.complete(_rows.reversed.join('\n'));
        }
        await pending;
        expect(client.updatingSubscriptions, isEmpty);
        expect(client.profiles.first.uri, _rows.first);
        expect(client.message, isEmpty);
        expect(client.subscriptions.single.toJson(), saved);
      });
    }
  }

  test('a scheduled request blocks approval and cannot undo deletion', () async {
    final due = await schedule();
    final review = await _serve(
      _short,
      () => client.previewSubscription(client.subscriptions.single),
    );
    final (:body, :pending) = await holdRefresh(due);
    await expectLater(review.apply(), throwsFormatException);
    expect(client.profiles, hasLength(188));
    await client.removeSubscription(id);
    body.complete(_full);
    await pending;
    expect(client.subscriptions, isEmpty);
    expect(client.profiles, isEmpty);
    expect(client.updatingSubscriptions, isEmpty);
    expect(client.message, isEmpty);
  });

  test('network failure respects retry time and isolates feed agents', () async {
    await schedule();
    final first = client.subscriptions.single;
    const other = 'https://other.invalid/list';
    await _route(
      (_, _) => _rows.first,
      () => client.importText(other, userAgent: 'Other/2'),
    );
    final second = client.subscriptions.last;
    await client.configureSubscription(
      second.id,
      autoUpdate: true,
      intervalMinutes: 60,
    );
    final tick = second.lastUpdated!.add(const Duration(minutes: 60));
    final calls = <(String, String)>[];
    Future<void> check(int minute) => _route((url, agent) {
      calls.add((url, agent));
      if (url == _url && minute == 0) throw const SocketException('offline');
      return url == _url ? _full : _short;
    }, () => client.checkSubscriptionUpdates(
      now: tick.add(Duration(minutes: minute)),
    ));

    await check(0);
    expect(calls, [(_url, 'First/1'), (other, 'Other/2')]);
    expect(client.subscriptions.first.lastUpdated, first.lastUpdated);
    expect(client.subscriptions.first.error, isNotEmpty);
    expect(client.subscriptions.last.error, isEmpty);
    expect(client.profiles.where((p) => p.subscriptionId == id), hasLength(188));
    expect(
      client.profiles.where((p) => p.subscriptionId == second.id),
      hasLength(2),
    );
    calls.clear();
    await check(14);
    expect(calls, isEmpty);
    await check(15);
    expect(calls, [(_url, 'First/1')]);
    expect(client.subscriptions.first.error, isEmpty);
  });

  test('a profile edited during comparison survives stale approval', () async {
    final source = client.subscriptions.single;
    final stale = await _serve(_short, () => client.previewSubscription(source));
    const edit = 'trojan://synthetic@192.0.2.2:1042#edited';
    await client.edit(42, edit, 'edited');
    await expectLater(stale.apply(), throwsFormatException);
    expect(client.profiles[42].uri, edit);
    expect(client.subscriptions.single, same(source));
    final fresh = await _serve(_short, () => client.previewSubscription(source));
    expect(fresh.current, 188);
    fresh.discard();
  });

  test('compare two and 188 profiles and apply the exact response once', () async {
    final initial = await _serve(
      _short,
      () => client.previewSubscription(client.subscriptions.single),
    );
    await initial.apply();
    await client.select(1);
    await client.toggleFavorite(1);
    final old = client.subscriptions.single;
    final path = File('${directory.path}/profiles.json');
    final before = await path.readAsString();
    final next = [
      ..._rows.take(2),
      for (int i = 3; i <= 188; i++)
        'vless://00000000-0000-4000-8000-000000000001@edge.invalid:443'
            '?security=tls&type=${i.isEven ? 'xhttp' : 'tcp'}&sni=host$i.invalid#Node-$i',
      _rows.first,
    ];
    final requests = <String>[];
    final review = await _serve(
      next.join('\n'),
      () => client.previewSubscription(old, userAgent: 'Fixture/1.0'),
      requests: requests,
    );
    expect(await path.readAsString(), before);
    expect(client.subscriptions.single, same(old));
    expect(client.profiles, hasLength(2));
    expect(review.current, 2);
    expect(review.received, 189);
    expect(review.imported, 188);
    expect(review.withSni, 186);
    expect(review.tcp, 95);
    expect(review.xhttp, 93);
    expect(review.duplicates, 1);
    expect(review.userAgentChanged, isTrue);
    expect(review.shrinks, isFalse);
    expect(review.format, SubscriptionFormat.links);
    final first = review.apply();
    await expectLater(review.apply(), throwsFormatException);
    await first;
    expect(requests, ['Fixture/1.0']);
    final restarted = open();
    addTearDown(restarted.dispose);
    await restarted.initialize();
    expect(restarted.profiles, hasLength(188));
    expect(restarted.profiles.last.sni, 'host188.invalid');
    expect(restarted.selected, 1);
    expect(restarted.profiles[1].favorite, isTrue);
    expect(restarted.subscriptions.single.userAgent, 'Fixture/1.0');
  });

  test(
    'discarding a smaller response preserves disk, agent and selection',
    () async {
      await client.select(187);
      final path = File('${directory.path}/profiles.json');
      final before = await path.readAsString();
      final source = client.subscriptions.single;
      final review = await _serve(
        _short,
        () => client.previewSubscription(source, userAgent: 'Fixture/1.0'),
      );
      expect(review.shrinks, isTrue);
      expect(review.userAgentChanged, isTrue);
      review.discard();
      await expectLater(review.apply(), throwsFormatException);
      expect(client.selected, 187);
      expect(client.subscriptions.single, same(source));
      expect(client.profiles, hasLength(188));
      expect(await path.readAsString(), before);
    },
  );

  test(
    'preview errors and concurrent agent changes cannot mutate the feed',
    () async {
      final source = client.subscriptions.single;
      final requests = <String>[];
      await expectLater(
        _serve(
          _short,
          () => client.previewSubscription(
            source,
            userAgent: 'Bearer credential',
          ),
          requests: requests,
        ),
        throwsFormatException,
      );
      expect(requests, isEmpty);
      await expectLater(
        _serve('invalid', () => client.previewSubscription(source)),
        throwsFormatException,
      );
      expect(client.subscriptions.single, same(source));
      final body = Completer<String>();
      final pending = _serve(
        body.future,
        () => client.previewSubscription(source),
      );
      await expectLater(
        client.previewSubscription(source),
        throwsFormatException,
      );
      await client.configureSubscription(id, userAgent: 'Changed/2');
      body.complete(_short);
      await expectLater(pending, throwsFormatException);
      expect(client.profiles, hasLength(188));
      expect(client.subscriptions.single.userAgent, 'Changed/2');
      expect(client.message, isEmpty);
    },
  );

  test(
    'approval cannot overwrite another refresh or re-added source',
    () async {
      for (final remove in [false, true]) {
        final source = client.subscriptions.single;
        final review = await _serve(
          _short,
          () => client.previewSubscription(source),
        );
        if (remove) {
          await client.removeSubscription(id);
          await _serve(_full, () => client.importText(_url));
        } else {
          await _serve(_full, () => client.updateSubscription(id));
        }
        final path = File('${directory.path}/profiles.json');
        final before = await path.readAsString();
        await expectLater(review.apply(), throwsFormatException);
        expect(client.profiles, hasLength(188));
        expect(await path.readAsString(), before);
      }
    },
  );

  test(
    'an old refresh cannot overwrite the same URL after re-import',
    () async {
      final body = Completer<String>();
      final refresh = _serve(body.future, () => client.updateSubscription(id));
      await client.removeSubscription(id);
      await _serve(_full, () => client.importText(_url));
      await client.select(187);
      await client.toggleFavorite(187);
      final selected = client.profiles.last;
      client.state = 'running';
      client.status['activeProfile'] = selected.fingerprint;
      final snapshot = client.subscriptions.single.toJson();
      body.complete(_short);
      await refresh;
      expect(client.profiles, hasLength(188));
      expect(client.activeProfileMismatch, isFalse);
      expect(client.updatingSubscriptions, isEmpty);
      final restarted = open();
      addTearDown(restarted.dispose);
      await restarted.initialize();
      expect(restarted.subscriptions.single.toJson(), snapshot);
      expect(restarted.profiles, hasLength(188));
      expect(
        restarted.profiles[restarted.selected].toJson(),
        selected.toJson(),
      );
    },
  );

  for (final reply in [_short, 'invalid']) {
    test(
      'ignore stale ${reply == _short ? 'data' : 'error'} after a User-Agent change',
      () async {
        final body = Completer<String>();
        final refresh = _serve(
          body.future,
          () => client.updateSubscription(id),
        );
        await client.configureSubscription(id, userAgent: 'Custom');
        final snapshot = client.subscriptions.single.toJson();
        body.complete(reply);
        await refresh;
        expect(client.subscriptions.single.toJson(), snapshot);
        expect(client.profiles, hasLength(188));
        expect(client.message, isEmpty);
      },
    );
  }

  test('re-import does not resurrect a deleted subscription', () async {
    final body = Completer<String>();
    final pending = _serve(body.future, () => client.importText(_url));
    await client.removeSubscription(id);
    body.complete(_short);
    await expectLater(pending, throwsFormatException);
    expect(client.subscriptions, isEmpty);
    expect(client.profiles, isEmpty);
  });

  test(
    'a reordered update preserves concurrent edits and selection',
    () async {
      final body = Completer<String>();
      final refresh = _serve(body.future, () => client.updateSubscription(id));
      await client.configureSubscription(id, title: 'Edited');
      await client.select(1);
      final chosen = client.profiles[1].id;
      body.complete(_rows.reversed.join('\n'));
      await refresh;
      expect(client.profiles, hasLength(188));
      expect(client.selected, 186);
      expect(client.profiles[client.selected].id, chosen);
      expect(client.subscriptions.single.title, 'Edited');
    },
  );
}
