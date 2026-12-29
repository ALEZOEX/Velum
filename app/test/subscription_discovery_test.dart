import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/subscription_review.dart';

import 'fixtures/expanded_subscription_http.dart';
import 'fixtures/subscription_http.dart';

const _uuid = '00000000-0000-4000-8000-000000000001';

Map<String, dynamic> _server(int n) => {
  'remarks': 'Server | $n',
  'protocol': 'vless',
  'settings': {'address': 'edge.invalid', 'port': 443, 'id': _uuid},
  'streamSettings': {
    'network': 'xhttp',
    'security': 'tls',
    'tlsSettings': {'serverName': 'name${n ~/ 2}.invalid'},
    'xhttpSettings': {'path': '/edge?a=b'},
  },
};

void main() {
  group('Android', () => _discoveryTests(android: true));
  group('Desktop', () => _discoveryTests(android: false));
}

void _discoveryTests({required bool android}) {
  final rows = List.generate(193, _server);
  final expanded = jsonEncode(rows);
  final initial = parseSubscription(
    jsonEncode(rows.take(4).toList()),
    fullXray: true,
  );
  final plain = initial.profiles
      .map((p) {
        final source = p.uri.split('?').first;
        final params = Uri.parse(p.uri).query
            .split('&')
            .reversed
            .join('&')
            .replaceAll('%2F', '/');
        return '$source?$params#${p.name.replaceAll(' ', '%20')}';
      })
      .join('\n');
  final short = base64.encode(utf8.encode(plain));
  late VelumClient client;
  late String original, full, url;
  final calls = <String>[];
  late bool hasTitle;
  Future<T> run<T>(Future<T> Function() task) => HttpOverrides.runZoned(
    task,
    createHttpClient: (_) => ExpandedSubscriptionHttp(
      original,
      full,
      calls,
      title: hasTitle,
      url: url,
    ),
  );
  Future<void> add({bool? xray, String? agent}) =>
      run(() => client.importText(url, fullXray: xray, userAgent: agent));
  Future<void> update() =>
      run(() => client.updateSubscription(client.subscriptions.single.id));
  setUp(() async {
    final path = await Directory.systemTemp.createTemp('velum-discovery-');
    addTearDown(() => path.delete(recursive: true));
    hasTitle = true;
    url = subscriptionTestUrl;
    full = expanded;
    original = short;
    calls.clear();
    client = android
        ? VelumClient.android(
            directory: path,
            request: (_, _) => fail('Unexpected platform call'),
          )
        : VelumClient(
            directory: path,
            daemonRequest: (_, _) => fail('Unexpected daemon call'),
          );
    addTearDown(client.dispose);
  });

  test(
    'ordinary paste expands four aliases to 193 and pins the format',
    () async {
      await add();
      expect(calls, ['compact', 'full']);
      expect(client.profiles, hasLength(193));
      expect(client.profiles.every((p) => p.sni.isNotEmpty), isTrue);
      expect(client.subscriptions.single.fullXray, isTrue);
      expect(client.subscriptions.single.url, url);
      expect(
        client.discoveryMessage(client.subscriptions.single),
        contains('Найден'),
      );
      full = 'not-json';
      await expectLater(update(), throwsFormatException);
      expect(calls, ['compact', 'full', 'full']);
      expect(client.profiles, hasLength(193));
    },
  );

  test(
    'manual update of an existing short feed preserves aliases and selection',
    () async {
      hasTitle = false;
      await add();
      expect(calls, ['compact']);
      expect(client.profiles, hasLength(4));
      await client.select(2);
      await client.toggleFavorite(2);
      await client.rename(2, 'My favourite');
      hasTitle = true;
      full = jsonEncode(rows.reversed.toList());
      await update();
      expect(calls, ['compact', 'compact', 'full']);
      final selected = client.profiles[client.selected];
      expect(selected.name, 'My favourite');
      expect(selected.favorite, isTrue);
      expect(selected.sni, 'name1.invalid');
      expect(client.profiles.where((p) => p.favorite), hasLength(1));
      expect(client.profiles, hasLength(193));
    },
  );

  if (!android) {
    test('live discovery preserves the exact URI despite parameter order', () async {
      hasTitle = false;
      await add();
      await client.select(2);
      await client.toggleFavorite(2);
      await client.rename(2, 'Personal');
      final active = client.profiles[2];
      client.state = 'running';
      client.status['activeProfile'] = active.fingerprint;
      hasTitle = true;
      full = jsonEncode(rows.reversed.toList());
      await update();
      await update();
      expect(calls, ['compact', 'compact', 'full', 'full']);
      expect(client.profiles, hasLength(rows.length));
      expect(client.profiles[client.selected].toJson(), active.toJson());
      expect(client.activeProfileMismatch, isFalse);
      expect(client.subscriptions.single.suggestedRouting, isNull);
      expect(client.subscriptions.single.approvedRouting, isNull);
    });

    test('replacement discovers before approval and saves without refetch', () async {
      client.state = 'disconnected';
      await add(xray: false);
      final source = client.subscriptions.single;
      url = 'https://other.invalid/new';
      final review = await run(
        () => client.previewSubscriptionReplacement(source, url),
      );
      expect((review.current, review.imported), (4, rows.length));
      expect(client.subscriptions.single, same(source));
      expect(client.profiles, hasLength(4));
      await run(review.apply);
      expect(calls, ['compact', 'compact', 'full']);
      expect(client.subscriptions.single.url, url);
      expect(client.subscriptions.single.fullXray, isTrue);
      expect(client.profiles, hasLength(rows.length));
    });
  }

  for (final paste in [false, true]) {
    test(
      'discovery cannot hide a removed favourite on ${paste ? 'paste' : 'refresh'}',
      () async {
        // The second response grows relative to the first, but loses the
        // two old aliases on name1. The count alone would permit the swap.
        hasTitle = false;
        await add();
        await client.select(2);
        await client.toggleFavorite(2);
        final chosen = client.profiles[2].id;
        final saved = client.profiles.map((p) => p.id).toList();
        final updated = client.subscriptions.single.lastUpdated;
        original = base64.encode(
          utf8.encode(plain.split('\n').take(2).join('\n')),
        );
        hasTitle = true;
        full = jsonEncode([
          rows[0],
          rows[1],
          rows[4],
          rows[5],
          if (paste) ...rows.skip(6),
        ]);

        await expectLater(
          paste ? add() : update(),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'warning',
              contains('Проверьте ответ подписки'),
            ),
          ),
        );
        expect(calls, ['compact', 'compact', 'full']);
        expect(client.subscriptions.single.lastUpdated, updated);
        expect(client.subscriptions.single.fullXray, isFalse);
        expect(client.profiles.map((p) => p.id), saved);
        expect(client.profiles[client.selected].id, chosen);
        expect(client.profiles[client.selected].favorite, isTrue);

        full = expanded;
        await update();
        expect(client.subscriptions.single.fullXray, isTrue);
        expect(client.profiles, hasLength(rows.length));
        expect(client.profiles[client.selected].favorite, isTrue);
        expect(client.profiles[client.selected].sni, 'name1.invalid');
      },
    );
  }

  test('a missing VLESS encryption uses the same default as Xray', () async {
    final omitted = plain.replaceAll('encryption=none&', '');
    expect(omitted, isNot(plain));
    original = base64.encode(utf8.encode(omitted));
    hasTitle = false;
    await add();
    expect(client.profiles, hasLength(4));
    await client.select(2);
    await client.toggleFavorite(2);
    final saved = client.profiles[2];
    expect(saved.uri, isNot(contains('encryption=')));
    hasTitle = true;
    await update();
    expect(calls, ['compact', 'compact', 'full']);
    expect(client.profiles, hasLength(193));
    final selected = client.profiles[client.selected];
    expect(selected.favorite, isTrue);
    expect(selected.name, saved.name);
    expect(selected.sni, saved.sni);
    expect(selected.uri, contains('encryption=none'));
    expect(selected.providerDigest, isNot(saved.providerDigest));
  });

  test('a repeated VLESS encryption cannot match a single default', () async {
    final repeated = plain.replaceFirst('encryption=none', 'encryption=none&encryption=none');
    expect(repeated, isNot(plain));
    original = base64.encode(utf8.encode(repeated));
    await add();
    expect(calls, ['compact', 'full']);
    expect(client.profiles, hasLength(4));
    expect(client.subscriptions.single.fullXray, isFalse);
  });

  test('an opt-out survives manual refresh', () async {
    await add(xray: false);
    await update();
    expect(calls, ['compact', 'compact']);
    expect(client.subscriptions.single.originalOnly, isTrue);
    expect(client.profiles, hasLength(4));
  });
  test('pasting again respects opt-out until the explicit discovery action', () async {
    await add(xray: false);
    await add();
    expect(calls, ['compact', 'compact']);
    await run(() => client.importText(url, resetSourceFormat: true));
    expect(calls, ['compact', 'compact', 'compact', 'full']);
    expect(client.subscriptions.single.originalOnly, isFalse);
    expect(client.subscriptions.single.fullXray, isTrue);
    expect(client.profiles, hasLength(rows.length));
    calls.clear();
    await run(() => client.importText(url, resetSourceFormat: true));
    expect(calls, ['compact', 'full']);
  });
  test('automatic review upgrades an opted-out feed only after save', () async {
    await add(xray: false);
    await client.select(2);
    await client.toggleFavorite(2);
    final old = client.subscriptions.single;
    final originalSni = client.profiles[2].sni;
    Future<SubscriptionReview> check() =>
        run(() => client.previewSubscription(old, resetSourceFormat: true));
    (await check()).discard();
    expect(calls, ['compact', 'compact', 'full']);
    expect(client.subscriptions.single, same(old));
    expect(old.originalOnly, isTrue);
    expect(client.profiles, hasLength(4));
    calls.clear();

    final reviewed = await check();
    expect(client.subscriptions.single, same(old));
    expect(reviewed.imported, 193);
    await reviewed.apply();
    expect(calls, ['compact', 'full']);
    final now = client.subscriptions.single;
    expect(now.fullXray, isTrue);
    expect(now.originalOnly, isFalse);
    expect(client.profiles, hasLength(193));
    expect(client.profiles[client.selected].favorite, isTrue);
    expect(client.profiles[client.selected].sni, originalSni);
    expect(client.discoveryMessage(now), contains('Найден'));
  });

  test('reset on a signed source never rewrites its query', () async {
    url += '?sig=fixture&token=a%2Bb';
    await add(xray: false);
    final review = await run(
      () => client.previewSubscription(
        client.subscriptions.single,
        resetSourceFormat: true,
      ),
    );
    await review.apply();
    expect(calls, ['compact', 'compact']);
    final now = client.subscriptions.single;
    expect(now.url, url);
    expect(now.originalOnly, isFalse);
    expect(now.fullXray, isFalse);
    expect(client.profiles, hasLength(4));
  });

  test('results are private and follow only the imported revision', () async {
    full = 'https://private.invalid/key';
    await add();
    final failed = client.subscriptions.single;
    final reason = client.discoveryMessage(failed);
    expect(reason, contains('Xray'));
    expect(reason, isNot(contains('private')));
    expect(jsonEncode(failed.toJson()), isNot(contains(reason!)));

    url = '$subscriptionTestUrl?token=redacted';
    await add();
    expect(
      client.discoveryMessage(client.subscriptions.last),
      'Полный список Xray не запрашивали. Velum не меняет такую ссылку автоматически.',
    );
    expect(client.discoveryMessage(failed), reason);
    expect(client.discoveryMessage(failed.copyWith(title: 'New')), isNull);

    url = subscriptionTestUrl;
    full = jsonEncode(rows.take(4).toList());
    await add();
    expect(
      client.discoveryMessage(client.subscriptions.first),
      contains('не больше'),
    );
    full = expanded.replaceFirst('name0.invalid', 'changed.invalid');
    await add();
    expect(
      client.discoveryMessage(client.subscriptions.first),
      contains('сопоставить'),
    );
    expect(calls, [
      'compact',
      'full',
      'compact',
      'compact',
      'full',
      'compact',
      'full',
    ]);
  });

  test('query strings and custom identities are never rewritten', () async {
    url = '$subscriptionTestUrl?token=redacted';
    await add();
    url = subscriptionTestUrl;
    await add(agent: 'Custom/1');
    expect(calls, ['compact', 'compact']);
  });
  test('automatic refresh does not probe a second endpoint', () async {
    hasTitle = false;
    await add();
    await client.configureSubscription(
      client.subscriptions.single.id,
      autoUpdate: true,
    );
    hasTitle = true;
    await run(
      () => client.checkSubscriptionUpdates(
        now: DateTime.now().add(const Duration(days: 2)),
      ),
    );
    expect(calls, ['compact', 'compact']);
    expect(client.profiles, hasLength(4));
  });
  test(
    'a different SNI, lost alias or malformed proposal keeps compact rows',
    () async {
      for (final response in [
        expanded.replaceFirst('name0.invalid', 'changed.invalid'),
        jsonEncode(rows.skip(1).toList()),
        'bad response',
      ]) {
        full = response;
        await add();
        expect(client.profiles, hasLength(4));
        expect(client.subscriptions.single.fullXray, isFalse);
        expect(client.profiles.first.sni, 'name0.invalid');
      }
      expect(calls, ['compact', 'full', 'compact', 'full', 'compact', 'full']);
    },
  );
}
