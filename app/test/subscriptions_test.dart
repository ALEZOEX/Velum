import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';

class _TrustedTestClient extends HttpOverrides {
  _TrustedTestClient(this.context);
  final SecurityContext context;
  @override
  HttpClient createHttpClient(SecurityContext? _) =>
      super.createHttpClient(context);
}

void main() {
  late Directory directory;
  late HttpServer server;
  late StreamSubscription<HttpRequest> requests;
  late SecurityContext trustedContext;
  late String body;
  late String userAgent;
  late int status;
  String? userInfo;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('velum-subscription-');
    final cert = '${directory.path}/cert.pem';
    final key = '${directory.path}/key.pem';
    final generated = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'ec',
      '-pkeyopt',
      'ec_paramgen_curve:P-256',
      '-nodes',
      '-keyout',
      key,
      '-out',
      cert,
      '-days',
      '1',
      '-subj',
      '/CN=localhost',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    expect(generated.exitCode, 0);
    final serverContext = SecurityContext()
      ..useCertificateChain(cert)
      ..usePrivateKey(key);
    trustedContext = SecurityContext(withTrustedRoots: true)
      ..setTrustedCertificates(cert);
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      serverContext,
    );
    body =
        'trojan://pass@192.0.2.1:443#First\ntrojan://pass@192.0.2.2:443#Second';
    status = 200;
    userInfo = 'upload=10; download=20; total=1024; expire=2000000000';
    userAgent = '';
    requests = server.listen((request) async {
      userAgent = request.headers.value(HttpHeaders.userAgentHeader) ?? '';
      request.response.statusCode = status;
      request.response.headers.set(
        'profile-title',
        'base64:${base64.encode(utf8.encode('Test subscription'))}',
      );
      if (userInfo != null) {
        request.response.headers.set('subscription-userinfo', userInfo!);
      }
      if (status != HttpStatus.notModified) request.response.write(body);
      await request.response.close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
    await requests.cancel();
    await directory.delete(recursive: true);
  });
  test('a provider-specific agent applies on first HTTPS fetch and is scoped to one feed', () async {
    final client = VelumClient.android(
      directory: Directory('${directory.path}/first-fetch'),
      request: (_, _) async => {'state': 'disconnected'},
    );
    addTearDown(client.dispose);
    final url = 'https://127.0.0.1:${server.port}/first';
    await HttpOverrides.runWithHttpOverrides(() async {
      for (final invalid in [
        ' ',
        'Provider/1\r\nCookie: bad',
        'Bearer example',
        'https://secret.invalid',
        'a' * 257,
      ]) {
        await expectLater(
          client.importText(url, userAgent: invalid),
          throwsFormatException,
        );
      }
      expect(userAgent, isEmpty);
      expect(client.subscriptions, isEmpty);

      await client.importText(url, userAgent: 'Provider/1');
      expect(userAgent, 'Provider/1');
      final id = client.subscriptions.single.id;
      expect(client.subscriptions.single.userAgent, userAgent);
      await client.importText('$url-other');
      expect(userAgent, 'Velum/0.2');
      await client.importText(url);
      expect(userAgent, 'Provider/1');
      final kept = client.profiles.map((profile) => profile.id).toList();

      status = HttpStatus.serviceUnavailable;
      await expectLater(
        client.importText(url, userAgent: 'Provider/2'),
        throwsFormatException,
      );
      expect(userAgent, 'Provider/2');
      expect(client.subscriptions.first.userAgent, 'Provider/1');
      expect(client.profiles.map((profile) => profile.id), kept);
      status = HttpStatus.ok;
      await client.importText(url, userAgent: 'Provider/3');
      expect(client.subscriptions.first.id, id);
      expect(client.subscriptions.first.userAgent, 'Provider/3');
      await client.updateSubscription(id);
      expect(userAgent, 'Provider/3');
      expect(client.subscriptions.last.userAgent, 'Velum/0.2');
    }, _TrustedTestClient(trustedContext));
  });

  test('Android keeps the selected group until a complete refresh', () async {
    final client = VelumClient.android(
      directory: Directory('${directory.path}/partial'),
      request: (_, _) async => {'state': 'disconnected'},
    );
    addTearDown(client.dispose);
    final source = 'https://127.0.0.1:${server.port}';
    await HttpOverrides.runWithHttpOverrides(() async {
      await client.importText('$source/first');
      final rows = List.generate(
        188,
        (i) => 'trojan://synthetic@192.0.2.3:${1000 + i}#Server-$i',
      );
      body = rows.join('\n');
      await client.importText('$source/second');
      final sub = client.subscriptions.last;
      await client.select(client.profiles.length - 1);
      final chosen = client.profiles[client.selected].id;
      final before = client.profiles.map((p) => p.toJson()).toList();

      final damaged = [...rows.take(2), ...List.filled(186, 'private-token')];
      for (final (code, payload, reason) in [
        (200, damaged.join('\n'), 'Некорректная запись 3 из 188'),
        (200, '  \n', 'пустой ответ'),
        (204, '', 'HTTP 204'),
        (304, '', 'HTTP 304'),
      ]) {
        status = code;
        body = payload;
        await expectLater(
          client.updateSubscription(sub.id),
          throwsFormatException,
        );
        final cached = client.subscriptions.last;
        expect(cached.error, contains(reason));
        expect(cached.error, isNot(contains('private-token')));
        expect(cached.lastUpdated, sub.lastUpdated);
        expect(cached.importSummary, sub.importSummary);
        expect(client.profiles.map((p) => p.toJson()), before);
        expect(client.profiles[client.selected].id, chosen);
      }

      status = 200;
      body = [rows.last, rows.first].join('\n');
      await expectLater(client.updateSubscription(sub.id), throwsFormatException);
      expect(client.profiles.map((p) => p.toJson()), before);
      expect(client.profiles[client.selected].id, chosen);
      final review = await client.previewSubscription(client.subscriptions.last);
      expect(review.shrinks, isTrue);
      await review.apply();
      expect(client.subscriptions.last.error, isEmpty);
      expect(
        client.profiles.where((p) => p.subscriptionId == sub.id),
        hasLength(2),
      );
      expect(client.profiles, hasLength(4));
      expect(client.profiles[client.selected].id, chosen);
    }, _TrustedTestClient(trustedContext));
  });

  test('only a successful refresh replaces the entire usage snapshot', () async {
    VelumClient android() => VelumClient.android(
      directory: Directory('${directory.path}/usage'),
      request: (_, _) async => {'state': 'disconnected'},
    );
    final client = android();
    addTearDown(client.dispose);
    final source = 'https://127.0.0.1:${server.port}/usage';
    await HttpOverrides.runWithHttpOverrides(() async {
      await client.importText(source);
      await client.select(1);
      final chosen = client.profiles[client.selected].id;
      final initial = client.subscriptions.single;
      final id = initial.id;
      expect(initial.expires?.millisecondsSinceEpoch, 2000000000000);
      await client.configureSubscription(
        id,
        title: 'Before',
        userAgent: 'Custom',
        autoUpdate: true,
        intervalMinutes: 45,
      );
      userInfo = 'download=0; upload=-1; total=bad; expire=0';
      for (status in [304, 403]) {
        await expectLater(client.updateSubscription(id), throwsFormatException);
        final cached = client.subscriptions.single;
        expect(cached.error, contains('HTTP $status'));
        expect(cached.lastUpdated, initial.lastUpdated);
        expect(cached.expires, initial.expires);
        expect((cached.upload, cached.download, cached.total), (10, 20, 1024));
      }

      status = 200;
      await client.updateSubscription(id);
      final partial = client.subscriptions.single;
      expect(partial.error, isEmpty);
      expect(partial.expires, isNull);
      expect((partial.upload, partial.download, partial.total), (null, 0, null));

      userInfo = 'upload=4; total=600; expire=1700000000';
      await client.updateSubscription(id);
      final expired = client.subscriptions.single;
      expect(expired.expires?.millisecondsSinceEpoch, 1700000000000);
      expect((expired.upload, expired.download, expired.total), (4, null, 600));

      userInfo = null;
      final refresh = client.importText(source);
      await client.configureSubscription(id, title: 'Personal');
      await refresh;
      final restarted = android();
      addTearDown(restarted.dispose);
      await restarted.initialize();
      final saved = restarted.subscriptions.single;
      expect((saved.upload, saved.download, saved.total), (null, null, null));
      expect(saved.expires, isNull);
      expect(saved.title, 'Personal');
      expect(saved.userAgent, 'Custom');
      expect(saved.autoUpdate, isTrue);
      expect(saved.intervalMinutes, 45);
      expect(restarted.profiles[restarted.selected].id, chosen);
    }, _TrustedTestClient(trustedContext));
  });

  test('HTTPS refresh replaces group atomically and preserves favorite/custom name', () async {
    final client = VelumClient(
      directory: Directory('${directory.path}/client'),
    );
    try {
      await HttpOverrides.runWithHttpOverrides(() async {
        await client.importText(
          'https://127.0.0.1:${server.port}/subscription',
        );
        final id = client.subscriptions.single.id;
        expect(client.subscriptions.single.title, 'Test subscription');
        expect(client.subscriptions.single.total, 1024);
        expect(client.profiles.length, 2);
        await client.toggleFavorite(0);
        await client.rename(0, 'Personal first');
        await client.configureSubscription(id, userAgent: 'Velum test agent');
        body = 'trojan://pass@192.0.2.1:443#Updated remote title\ntrojan://pass@192.0.2.3:443#Third';
        await client.updateSubscription(id);
        expect(userAgent, 'Velum test agent');
        expect(client.profiles.first.name, 'Personal first');
        expect(client.profiles.first.favorite, true);
        expect(client.profiles.last.server, '192.0.2.3');
        body = 'not a valid server';
        await expectLater(client.updateSubscription(id), throwsFormatException);
        expect(client.profiles.length, 2);
        expect(client.profiles.last.server, '192.0.2.3');
        status = 302;
        await expectLater(
          client.importText('https://127.0.0.1:${server.port}/other'),
          throwsFormatException,
        );
        expect(client.subscriptions.length, 1);
      }, _TrustedTestClient(trustedContext));
    } finally {
      client.dispose();
    }
  });

  test(
    'Android HTTPS reads plain and Base64 Xray JSON as one collection',
    () async {
      final client = VelumClient.android(
        directory: Directory('${directory.path}/json'),
        request: (_, _) async => {'state': 'disconnected'},
      );
      addTearDown(client.dispose);
      final rows = List.generate(
        188,
        (i) => {
          'remarks': 'Profile-$i',
          'protocol': 'vless',
          'settings': {
            'vnext': [
              {
                'address': '192.0.2.1',
                'port': 443,
                'users': [
                  {'id': '00000000-0000-4000-8000-000000000001'},
                ],
              },
            ],
          },
          'streamSettings': {
            'network': 'xhttp',
            'security': 'tls',
            'tlsSettings': {'serverName': 'front.test'},
            'xhttpSettings': {'host': 'http.test', 'path': '/test'},
          },
        },
      );
      final source = 'https://127.0.0.1:${server.port}/json';
      await HttpOverrides.runWithHttpOverrides(() async {
        body = const JsonEncoder.withIndent('  ').convert(rows);
        await client.importText(source);
        final id = client.subscriptions.single.id;
        expect(client.subscriptions.single.importFormat, SubscriptionFormat.xray);
        final identities = client.profiles.map((p) => p.id).toList();
        expect(identities.toSet(), hasLength(188));
        expect(client.profiles.last.name, 'Profile-187');
        expect(client.profiles.last.sni, 'front.test');
        expect(
          Uri.parse(client.profiles.last.uri).queryParameters['host'],
          'http.test',
        );
        body = base64.encode(utf8.encode('  \n$body'));
        await client.updateSubscription(id);
        expect(client.subscriptions.single.importFormat, SubscriptionFormat.encodedXray);
        expect(client.profiles.map((p) => p.id), identities);
        body = jsonEncode(rows).replaceFirst(
          '"tlsSettings":',
          '"tlsSettings":{"serverName":"other.invalid"},"tlsSettings":',
        );
        await expectLater(client.updateSubscription(id), throwsFormatException);
        final retained = client.subscriptions.single;
        expect(retained.error, 'Импорт отменён. В JSON есть повторяющиеся поля.');
        expect(retained.importFormat, SubscriptionFormat.encodedXray);
        expect(client.profiles.map((p) => p.id), identities);
        expect(client.profiles.first.sni, 'front.test');
        body = base64.encode(
          utf8.encode(jsonEncode(List.filled(501, rows.first))),
        );
        await expectLater(client.updateSubscription(id), throwsFormatException);
        expect(client.subscriptions.single.importFormat, SubscriptionFormat.encodedXray);
        expect(client.profiles.map((p) => p.id), identities);
      }, _TrustedTestClient(trustedContext));
    },
  );

  group('Xray refresh on a second provider', () {
    VelumClient android() => VelumClient.android(
      directory: Directory('${directory.path}/legacy'),
      request: (_, _) async => {'state': 'disconnected'},
    );
    Map<String, Object> row(
      String label,
      String address, {
      String user = '00000000-0000-4000-8000-000000000001',
      String sni = 'front.test',
      String network = 'tcp',
      int port = 443,
    }) => {
      'remarks': label,
      'protocol': 'vless',
      'settings': {
        'vnext': [
          {
            'address': address,
            'port': port,
            'users': [
              {'id': user},
            ],
          },
        ],
      },
      'streamSettings': {
        'network': network,
        'security': 'tls',
        'tlsSettings': {'serverName': sni},
      },
    };

    Future<VelumClient> prepare(List<Object> rows) async {
      final client = android();
      addTearDown(client.dispose);
      final source = 'https://127.0.0.1:${server.port}';
      body = jsonEncode([rows.last]);
      await client.importText('$source/first');
      body = jsonEncode(rows);
      await client.importText('$source/second');
      final index = client.profiles.length - 1;
      await client.select(index);
      await client.toggleFavorite(index);
      await client.rename(index, 'Personal');
      return client;
    }

    test('matches multiple legacy percent escapes on one endpoint', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        const host = '192.0.2.1';
        // Old JSON encoding emitted the same URIs as literal spaces.
        final client = await prepare([row('A 1', host), row('B 1', host)]);
        final old = client.profiles.last;
        body = jsonEncode([row('B%201', host), row('A%201', host)]);
        await client.updateSubscription(client.subscriptions.last.id);
        final current = client.profiles[client.selected];
        expect(current.id, old.id);
        expect(current.uri, endsWith('#B%25201'));
        expect(current.name, 'Personal');
        expect(client.profiles.where((p) => p.favorite).single, current);
        expect(client.profiles.last.name, 'A%201');
      }, _TrustedTestClient(trustedContext));
    });

    test('an exact old label wins over a literal escape', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        const host = '192.0.2.1';
        final client = await prepare([row('North 1', host)]);
        final old = client.profiles.last;
        body = jsonEncode([row('North%201', host), row('North 1', host)]);
        await client.updateSubscription(client.subscriptions.last.id);
        expect(client.profiles[client.selected].id, old.id);
        expect(client.profiles.where((p) => p.favorite).single.uri, old.uri);
        expect(client.profiles[1].name, 'North%201');
      }, _TrustedTestClient(trustedContext));
    });

    test('only preferences follow a unique host rotation after reload', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final other = row('Other', '192.0.2.2');
        final client = await prepare([other, row('North', '192.0.2.1')]);
        final old = client.profiles.last;
        client.profiles.last = old.copyWith(
          latencyMs: 42,
          lastChecked: DateTime.utc(2025),
        );
        body = jsonEncode([row('North', '192.0.2.3'), other]);
        await client.updateSubscription(client.subscriptions.last.id);
        final restarted = android();
        addTearDown(restarted.dispose);
        await restarted.initialize();
        final current = restarted.profiles[restarted.selected];
        expect(current.subscriptionId, old.subscriptionId);
        expect(current.server, '192.0.2.3');
        expect(current.id, isNot(old.id));
        expect(current.name, 'Personal');
        expect(current.customName, isTrue);
        expect(current.favorite, isTrue);
        expect(current.latencyMs, isNull);
        expect(current.lastChecked, isNull);
        expect(restarted.profiles.first.favorite, isFalse);
      }, _TrustedTestClient(trustedContext));
    });

    const host = '192.0.2.3';
    for (final (reason, rows) in [
      ('UUID', [row('North', host, user: '00000000-0000-4000-8000-000000000002')]),
      ('SNI', [row('North', host, sni: 'other.test')]),
      ('transport', [row('North', host, network: 'xhttp')]),
      ('port', [row('North', host, port: 444)]),
      ('ambiguous label', [row('North', host), row('North', '192.0.2.4')]),
    ]) {
      test('does not transfer preferences on changed $reason', () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final other = row('Other', '192.0.2.2');
          final client = await prepare([other, row('North', '192.0.2.1')]);
          final old = client.profiles.last;
          client
            ..state = 'running'
            ..status = {'state': 'running', 'activeProfile': old.fingerprint};
          body = jsonEncode([other, ...rows]);
          await client.updateSubscription(client.subscriptions.last.id);
          expect(client.activeProfile, old.fingerprint);
          expect(client.profiles.any((p) => p.id == old.id), isFalse);
          expect(client.profiles.any((p) => p.favorite || p.customName), isFalse);
        }, _TrustedTestClient(trustedContext));
      });
    }
  });

  test('Android HTTPS keeps distinct labels, selection and SNI after refresh and reload', () async {
    VelumClient android() => VelumClient.android(
      directory: Directory('${directory.path}/android'),
      request: (_, _) async => {'state': 'disconnected'},
    );
    final client = android();
    addTearDown(client.dispose);
    final urls = List.generate(
      188,
      (i) =>
          'trojan://synthetic@192.0.2.${1 + i % 2}:443?serverName=front.test#Server-$i',
    );
    final source = 'https://127.0.0.1:${server.port}/profiles';
    await HttpOverrides.runWithHttpOverrides(() async {
      body = base64.encode(utf8.encode([...urls, urls.first].join('\r\n')));
      await client.importText(source);
      final sub = client.subscriptions.single;
      expect(client.filteredProfiles(subscriptionId: sub.id), hasLength(188));
      expect(
        client.lastImportSummary,
        'Импортировано 188 из 189. Пропущено дублей 1.',
      );
      expect(sub.importSummary, client.lastImportSummary);
      expect(sub.importFormat, SubscriptionFormat.encodedLinks);
      expect(client.profiles.map((p) => p.sni), everyElement('front.test'));

      await client.select(12);
      final chosen = client.profiles[12].id;
      await client.rename(12, 'Personal');
      await client.toggleFavorite(12);
      body = urls.first;
      await client.importText('$source/second');
      final otherId = client.profiles.last.id;

      final renamed = urls[12].replaceFirst('#Server-12', '#Renamed');
      body = [...urls.reversed]
          .join('\n')
          .replaceFirst('${urls[12]}\n', '$renamed\n');
      await client.updateSubscription(sub.id);
      expect(client.profiles[client.selected].uri, renamed);
      expect(client.profiles[client.selected].id, chosen);
      expect(client.profiles[client.selected].name, 'Personal');

      // Reusing an old label must not steal the renamed row's ID.
      body = [...urls, renamed].join('\n');
      await client.updateSubscription(sub.id);
      expect(client.profiles.last.id, otherId);
      expect(client.profiles[client.selected].id, chosen);
      expect(client.profiles[client.selected].uri, renamed);
      expect(client.profiles.map((p) => p.id).toSet(), hasLength(190));
      expect(client.profiles.where((p) => p.favorite).single.id, chosen);

      body = '${urls.first}\ninvalid://sensitive-token@hidden.invalid:443';
      await expectLater(
        client.updateSubscription(sub.id),
        throwsFormatException,
      );
      expect(client.subscriptions.first.error, contains('2 из 2'));
      expect(
        client.subscriptions.first.error,
        isNot(contains('sensitive-token')),
      );
      expect(client.exportBackup(), isNot(contains('sensitive-token')));
      expect(client.profiles, hasLength(190));

      final restarted = android();
      addTearDown(restarted.dispose);
      await restarted.initialize();
      expect(
        restarted.profiles.map((p) => p.id),
        client.profiles.map((p) => p.id),
      );
      expect(restarted.subscriptions.first.importFormat, SubscriptionFormat.links);
      expect(restarted.profiles[restarted.selected].id, chosen);
      expect(restarted.profiles[restarted.selected].sni, 'front.test');
      expect(
        restarted.subscriptions.first.importSummary,
        contains('189 из 189'),
      );
    }, _TrustedTestClient(trustedContext));
  });
}
