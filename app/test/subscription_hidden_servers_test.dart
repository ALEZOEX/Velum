import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

import 'fixtures/subscription_http.dart';

const _one = 'trojan://synthetic@a.invalid:443?type=xhttp&sni=test.invalid#One';
const _two = 'trojan://synthetic@a.invalid:443?type=xhttp&sni=test.invalid#Two';
const _three = 'trojan://other@b.invalid:443#Three';
const _feed = '$_one\n$_one\n$_two\n$_three';

Future<T> _serve<T>(Future<T> Function() action, [String body = _feed]) =>
    HttpOverrides.runZoned(
      action,
      createHttpClient: (_) => SubscriptionHttp(body),
    );

void main() {
  late Directory directory;
  late VelumClient client;
  Subscription source() => client.subscriptions.single;
  Future<void> refresh() => client.updateSubscription(source().id);
  Future<void> reimport() => client.importText(subscriptionTestUrl);

  VelumClient open() {
    final instance = VelumClient.android(
      directory: directory,
      request: (_, _) async => {'state': 'disconnected'},
    )..state = 'disconnected';
    addTearDown(instance.dispose);
    return instance;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-hidden-');
    addTearDown(() => directory.delete(recursive: true));
    client = open();
    await _serve(reimport);
  });

  test(
    'hide survives restart, refresh, reimport, approval and auto refresh',
    () async {
      await client.select(2);
      await client.hideSubscriptionProfile(client.profiles.first);
      expect(client.profiles[client.selected].uri, _three);
      final hash = sha256.convert(utf8.encode(_one)).toString();
      expect(source().toJson()['hiddenServers'], [hash]);
      expect(client.exportBackup(), isNot(contains(_one)));
      client = open();
      await client.initialize();
      expect(source().hiddenServers, {hash});
      expect(() => source().hiddenServers.clear(), throwsUnsupportedError);
      await _serve(refresh);
      await _serve(reimport);
      expect(
        client.lastImportSummary,
        'Импортировано 2 из 4. Пропущено дублей 1. Скрыто 1.',
      );
      final review = await _serve(() => client.previewSubscription(source()));
      expect(
        (
          review.current,
          review.received,
          review.imported,
          review.hidden,
          review.duplicates,
        ),
        (2, 4, 2, 1, 1),
      );
      expect((review.tcp, review.withSni, review.xhttp), (1, 1, 1));
      await review.apply();
      await client.configureSubscription(
        source().id,
        autoUpdate: true,
        intervalMinutes: 15,
      );
      await _serve(
        () => client.checkSubscriptionUpdates(
          now: source().lastUpdated!.add(const Duration(hours: 1)),
        ),
        '$_three\n$_one\n$_two',
      );
      expect(client.profiles.map((p) => p.uri), [_three, _two]);
      await client.resetHiddenServers(source());
      expect(source().toJson(), isNot(contains('hiddenServers')));
      expect(client.profiles, hasLength(2));
      await _serve(refresh);
      expect(client.profiles.map((p) => p.uri), [_one, _two, _three]);
    },
  );

  test('all hidden response requires approval when visible servers would disappear', () async {
    await client.hideSubscriptionProfile(client.profiles.first);
    await expectLater(_serve(refresh, '$_one\n$_one'), throwsFormatException);
    expect(client.profiles, hasLength(2));
    client = open();
    await client.initialize();
    expect(
      source().declinedReply!.summary,
      contains('Дубликаты 1 · Скрыто 1 · К импорту 0'),
    );
    final review = await _serve(
      () => client.previewSubscription(source()),
      _one,
    );
    expect(review.shrinks, isTrue);
    await review.apply();
    expect(client.profiles, isEmpty);
    await _serve(refresh, _one);
    expect(client.profiles, isEmpty);
    await client.resetHiddenServers(source());
    await _serve(refresh, _one);
    expect(client.profiles.single.uri, _one);
  });

  test('queued selection changes, active session and stale references block hiding', () async {
    final first = client.profiles.first;
    final selection = client.select(2);
    await expectLater(
      client.hideSubscriptionProfile(first),
      throwsFormatException,
    );
    await selection;
    client.state = 'running';
    client.status = {'activeProfile': first.fingerprint};
    await expectLater(
      client.hideSubscriptionProfile(first),
      throwsFormatException,
    );
    client.state = 'disconnected';
    client.status = {};
    await _serve(refresh);
    await expectLater(
      client.hideSubscriptionProfile(first),
      throwsFormatException,
    );
    expect(client.profiles, hasLength(3));
    expect(source().hiddenServers, isEmpty);
  });

  test(
    'hiding and reset invalidate outstanding reviews and stale resets',
    () async {
      final old = source();
      final pending = await _serve(() => client.previewSubscription(old));
      await client.hideSubscriptionProfile(client.profiles.first);
      await expectLater(pending.apply(), throwsFormatException);
      await expectLater(client.resetHiddenServers(old), throwsFormatException);
      final newer = await _serve(() => client.previewSubscription(source()));
      await client.resetHiddenServers(source());
      await expectLater(newer.apply(), throwsFormatException);
      expect(source().hiddenServers, isEmpty);
      expect(client.profiles, hasLength(2));
    },
  );

  test(
    'ordinary removal is temporary and local profiles cannot be hidden',
    () async {
      await client.remove(0);
      await _serve(refresh);
      expect(client.profiles.first.uri, _one);
      await client.importText(_one);
      await expectLater(
        client.hideSubscriptionProfile(client.profiles.last),
        throwsFormatException,
      );
      await client.hideSubscriptionProfile(client.profiles.first);
      await _serve(refresh);
      expect(
        client.profiles.singleWhere((p) => p.uri == _one).subscriptionId,
        isNull,
      );
    },
  );

  test(
    'invalid keys rejected on restore without changing existing rows',
    () async {
      final backup = jsonDecode(client.exportBackup());
      final hash = 'a' * 64;
      for (final value in [
        null,
        hash,
        [_one],
        [hash, hash],
        ['A' * 64],
        [1],
        ['a' * 63],
      ]) {
        backup['subscriptions'].single['hiddenServers'] = value;
        await expectLater(
          client.restoreBackup(jsonEncode(backup)),
          throwsFormatException,
        );
        expect(source().hiddenServers, isEmpty);
        expect(client.profiles, hasLength(3));
      }
    },
  );
  test(
    'hidden digest follows the provider label after a live rename',
    () async {
      final live = client.profiles.last;
      client.state = 'running';
      client.status = {'activeProfile': live.fingerprint};
      const renamed = '${_three}New';
      await _serve(refresh, '$_one\n$_two\n$renamed');
      final changed = client.profiles.last;
      expect(changed.uri, _three);
      expect(changed.providerUri, renamed);
      await expectLater(
        client.hideSubscriptionProfile(changed),
        throwsFormatException,
      );
      client.state = 'disconnected';
      client.status = {};
      await client.hideSubscriptionProfile(changed);
      await _serve(refresh, '$_one\n$_two\n$renamed\n$_three');
      expect(client.profiles.map((p) => p.uri), [_one, _two, _three]);
    },
  );

  test('can hide the last server and undo on a subsequent refresh', () async {
    while (client.profiles.isNotEmpty) {
      await client.hideSubscriptionProfile(client.profiles.first);
    }
    await _serve(refresh);
    expect(client.profiles, isEmpty);
    expect(client.selected, 0);
    await client.resetHiddenServers(source());
    await _serve(refresh);
    expect(client.profiles, hasLength(3));
  });

  test('in-flight refresh cannot undo a new exclusion or a reset', () async {
    await _serve(() async {
      final pending = refresh();
      await client.hideSubscriptionProfile(client.profiles.first);
      await pending;
    });
    expect(source().hiddenServers, hasLength(1));
    expect(client.profiles.map((p) => p.uri), [_two, _three]);
    await _serve(() async {
      final pending = refresh();
      await client.resetHiddenServers(source());
      await pending;
    });
    expect(source().hiddenServers, isEmpty);
    await _serve(refresh);
    expect(client.profiles.first.uri, _one);
  });
}
