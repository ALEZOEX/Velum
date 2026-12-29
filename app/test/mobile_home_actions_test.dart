import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_quick_actions.dart';
import 'package:velum/subscription_review.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  factory _Client() {
    late _Client client;
    client = _Client._((method, body) => client.command(method, body));
    return client;
  }

  _Client._(DaemonRequest request)
    : super.android(directory: Directory('unused'), request: request) {
    state = 'disconnected';
    for (final id in ['a', 'b']) {
      subscriptions.add(
        Subscription(
          id: id,
          title: 'Source $id',
          url: 'https://feed.invalid/private-$id',
        ),
      );
    }
    profiles.addAll([
      parseProfile('socks5://other.invalid:1080#Other', subscriptionId: 'b'),
      parseProfile('socks5://first.invalid:1080#First', subscriptionId: 'a'),
      parseProfile(
        'trojan://synthetic@second.invalid:443#Second',
        subscriptionId: 'a',
      ),
      parseProfile('socks5://manual.invalid:1080#Manual'),
    ]);
    selected = 1;
  }

  int previews = 0;
  Subscription? compact;

  @override
  String? discoveryMessage(Subscription source) =>
      identical(source, compact) ? 'Полный список Xray не запрашивали.' : null;

  @override
  Future<SubscriptionReview> previewSubscription(
    Subscription source, {
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    previews++;
    throw const FormatException('Unexpected preview');
  }

  final switches = <int>[];

  @override
  Future<void> activateProfile(int index) async {
    switches.add(index);
    selected = index;
    notifyListeners();
  }

  final choices = <int>[];
  final updates = <String>[];
  String failure = '';
  int activePings = 0;
  final checks = <Profile?>[];
  final owners = <Object>[];
  final stops = <Object>[];
  List<Profile>? members;
  Future<int?> Function(Profile?)? check;

  @override
  List<Profile> providerAutoCandidates(Subscription source) =>
      members ?? const [];

  Future<Map<String, dynamic>> command(
    String method,
    Map<String, dynamic>? body,
  ) async {
    switch (method) {
      case 'proxyCheck':
        final data = body!['request'];
        final candidate = data == null
            ? null
            : profiles.singleWhere((p) => p.uri == jsonDecode(data)['uri']);
        checks.add(candidate);
        owners.add(body['id']);
        final ms = await check!(candidate);
        return {'latencyMs': ?ms};
      case 'cancelProxyCheck':
        stops.add(body!['id']);
        return {'cancelled': true};
      case 'status':
        return {...status, 'state': state, 'mode': mode};
      default:
        fail('Unexpected platform call: $method');
    }
  }

  Completer<int?>? result;

  @override
  Future<int?> pingActiveAndroidEndpoint() async {
    activePings++;
    if (failure == 'unsupported') throw UnsupportedError('test');
    return result?.future ?? Future.value(18);
  }

  @override
  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async {
    expect(allowed(), isTrue);
    final index = profiles.indexOf(target);
    choices.add(index);
    selected = index;
    notifyListeners();
    return true;
  }

  @override
  Future<void> updateSubscription(String id) async {
    updates.add(id);
    if (failure.isNotEmpty) {
      subscriptions[0] = subscriptions[0].copyWith(error: failure);
      notifyListeners();
      throw FormatException(failure);
    }
    profiles[2] = parseProfile(
      'socks5://new.invalid:1080#New',
      subscriptionId: id,
    );
    subscriptions[0] = subscriptions[0].copyWith(
      lastUpdated: DateTime.utc(2026),
    );
    if (compact != null) compact = subscriptions.first;
    notifyListeners();
  }
}

void main() {
  late _Client client;
  final dials = <String>[];
  final failures = <String>{};
  Completer<Socket>? pending;
  int cancelled = 0;

  setUpAll(() async {
    await (FontLoader(
      'ArenaSans',
    )..addFont(rootBundle.load('assets/fonts/NotoSans-Regular.ttf'))).load();
  });

  setUp(() {
    client = _Client();
    dials.clear();
    failures.clear();
    pending = null;
    cancelled = 0;
  });
  tearDown(() => client.dispose());

  Future<ConnectionTask<Socket>> connect(String host, int port) async {
    dials.add(host);
    if (failures.contains(host)) throw const SocketException('unavailable');
    return ConnectionTask.fromSocket(
      pending?.future ?? Future<Socket>.value(_Socket()),
      () => cancelled++,
    );
  }

  Future<void> mount(WidgetTester t) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) =>
                MobileQuickActions(client: client, connect: connect),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> autoTcp(WidgetTester t, {bool twice = false}) async {
    final before = dials.length;
    final point = t.getCenter(find.text('Автоподбор'));
    await t.tapAt(point);
    if (twice) await t.tapAt(point);
    await t.pumpAndSettle();
    expect(dials, hasLength(before));
    await t.tap(find.text('Только TCP'));
    await t.pumpAndSettle();
  }

  Future<void> startHttps(WidgetTester t) async {
    await t.tap(find.text('Автоподбор'));
    await t.pumpAndSettle();
    expect(find.textContaining('example.com'), findsOneWidget);
    expect(dials, isEmpty);
    expect(client.checks, isEmpty);
    await t.tap(find.text('Проверить через серверы'));
    await t.pumpAndSettle();
  }

  testWidgets(
    'one TCP dial authenticates each credential separately on demand',
    (t) async {
      final other = client.profiles[2] = parseProfile(
        'socks5://name:password@first.invalid:1080#Other',
        subscriptionId: 'a',
      );
      final original = client.profiles[1];
      client.check = (p) async => p == other ? 81 : null;
      await mount(t);
      await startHttps(t);
      expect(dials, ['first.invalid']);
      expect(client.checks, [original, other]);
      expect(client.choices, [2]);
      expect(client.running, isFalse);
      expect(client.switches, isEmpty);
      expect(find.text('Выбран по HTTPS · 81 мс'), findsOneWidget);
      expect(find.textContaining('password'), findsNothing);
    },
  );

  testWidgets('provider group restricts home choice, no TCP fallback', (
    t,
  ) async {
    client.members = [client.profiles[2]];
    client.check = (_) async => null;
    await mount(t);
    await startHttps(t);
    expect(dials, ['second.invalid']);
    expect(client.checks, client.members);
    expect(client.choices, isEmpty);
    expect(client.selected, 1);
    expect(find.textContaining('HTTPS не прошёл'), findsOneWidget);
    expect(find.textContaining('Выбран'), findsNothing);
  });

  for (final reason in ['cancel', 'deadline', 'update', 'dispose']) {
    testWidgets('idle HTTPS ignores late success after $reason', (t) async {
      final reply = Completer<int?>();
      if (reason == 'deadline') {
        client.profiles.add(
          parseProfile(
            'socks5://third.invalid:1080#Third',
            subscriptionId: 'a',
          ),
        );
      }
      client.check = (_) => reply.future;
      await mount(t);
      await startHttps(t);
      expect(client.checks, hasLength(1));
      final stop = find.textContaining('Отмена · HTTPS');
      expect(stop, findsOneWidget);
      switch (reason) {
        case 'cancel':
          await t.tap(stop);
        case 'deadline':
          await t.pump(const Duration(seconds: 30));
        case 'update':
          client.profiles[2] = client.profiles[2].copyWith(name: 'New');
          client.notifyListeners();
        case 'dispose':
          await t.pumpWidget(const SizedBox.shrink());
      }
      await t.pumpAndSettle();
      expect(client.stops, client.owners);
      expect(stop, findsNothing);
      reply.complete(9);
      await t.pumpAndSettle();
      expect(client.checks, hasLength(reason == 'deadline' ? 3 : 1));
      expect(client.choices, isEmpty);
      expect(find.textContaining('Выбран'), findsNothing);
    });
  }

  testWidgets('a legacy session cannot verify a subscription by URI alone', (
    t,
  ) async {
    client.state = 'running';
    client.status = {'activeProfile': client.profiles[1].fingerprint};
    // The test client and its first status future predate the widget clock.
    await t.runAsync(client.refresh);
    await mount(t);
    expect(client.activeProfileMismatch, isTrue);
    expect(find.text('Проверить HTTPS'), findsNothing);
    expect(client.checks, isEmpty);
  });

  testWidgets(
    'active HTTPS uses one native check, never marks VPN verified itself',
    (t) async {
      client.state = 'running';
      client.status = {
        'activeProfile': client.profiles[1].fingerprint,
        'activeSource': 'ca978112ca1bbdca', // Native marker for source a.
      };
      final reply = Completer<int?>();
      client.check = (_) => reply.future;
      await mount(t);
      expect(client.checks, isEmpty);
      expect(find.textContaining('example.com'), findsOneWidget);
      final check = find.text('Проверить HTTPS');
      await t.tap(check);
      await t.tap(check);
      await t.pumpAndSettle();
      expect(client.checks, [null]);
      expect(find.textContaining('Проверяем HTTPS'), findsOneWidget);
      reply.complete(null);
      await t.pumpAndSettle();
      expect(find.textContaining('HTTPS не прошёл'), findsOneWidget);
      expect(client.running, isTrue);
      expect(client.verified, isFalse);
      final retry = Completer<int?>();
      client.check = (_) => retry.future;
      await t.tap(check);
      await t.pumpAndSettle();
      expect(find.textContaining('HTTPS не прошёл'), findsNothing);
      client.state = 'reconnecting';
      client.notifyListeners();
      await t.pump();
      expect(client.stops, [client.owners.last]);
      retry.complete(98);
      await t.pumpAndSettle();
      expect(find.textContaining('98 мс'), findsNothing);
      expect(client.choices, isEmpty);
      expect(dials, isEmpty);
    },
  );

  testWidgets('active check fits narrow screens and expires on a new session', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    client.state = 'running';
    client.status = {
      'activeProfile': client.profiles[1].fingerprint,
      'activeSource': 'ca978112ca1bbdca', // Native marker for source a.
    };
    client.check = (_) async => 57;
    await mount(t);
    expect(find.textContaining('example.com').hitTestable(), findsOneWidget);
    final count = find.text('Серверов в подписке · 2');
    expect(count.hitTestable(), findsOneWidget);
    expect(
      find.ancestor(of: count, matching: find.bySubtype<TextButton>()),
      findsNothing,
    );
    await t.tap(find.text('Проверить HTTPS'));
    await t.pumpAndSettle();
    expect(find.text('HTTPS · 57 мс'), findsOneWidget);
    expect(client.verified, isFalse);
    client.state = 'disconnected';
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.textContaining('57 мс'), findsNothing);
    expect(find.text('Автоподбор'), findsOneWidget);
  });

  testWidgets('provider membership change during choice does not dial', (
    t,
  ) async {
    await mount(t);
    await t.tap(find.text('Автоподбор'));
    await t.pumpAndSettle();
    client.members = [client.profiles[2]];
    client.notifyListeners();
    await t.tap(find.text('Проверить через серверы'));
    await t.pumpAndSettle();
    expect(dials, isEmpty);
    expect(client.checks, isEmpty);
    expect(client.choices, isEmpty);
  });

  for (final size in [
    const Size(320, 568),
    const Size(740, 360),
    const Size(360, 640),
    const Size(360, 740),
    const Size(390, 844),
  ]) {
    testWidgets('home actions are accessible at $size', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      if (size.height == 740) {
        t.view.padding = const FakeViewPadding(top: 32, bottom: 24);
        client.profiles[1] = client.profiles[1].copyWith(
          name: 'Очень длинное название сервера из подписки',
          favorite: true,
        );
      }
      if (size.width == 320) {
        t.platformDispatcher.textScaleFactorTestValue = 1.5;
      }
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      for (final label in ['Пинг', 'Автоподбор', 'Обновить']) {
        final button = label == 'Обновить'
            ? find.byKey(const ValueKey('home-refresh-a'))
            : find.widgetWithText(TextButton, label);
        if (size.width == 320 || size.width > size.height) {
          await t.dragUntilVisible(
            button,
            find.byKey(const ValueKey('home-feed')),
            const Offset(0, -100),
          );
          await t.pumpAndSettle();
        }
        expect(button.hitTestable(), findsOneWidget);
        if (label == 'Обновить') {
          expect(find.bySemanticsLabel(label), findsOneWidget);
        }
        if (size.height == 740) {
          expect(
            t.getRect(button).bottom,
            lessThan(t.getRect(find.text('Избранное')).top),
          );
        }
        expect(t.getSize(button).shortestSide, greaterThanOrEqualTo(48));
      }
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('VPN shows the current source first and selects inline once', (
    t,
  ) async {
    client.subscriptions[1] = client.subscriptions[1].copyWith(
      title: 'https://feed.invalid/private-b',
    );
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    expect(
      find.byTooltip('Автоподбор по HTTPS или TCP в текущей подписке'),
      findsOneWidget,
    );
    final second = find.byKey(ObjectKey(client.profiles[2]));
    final other = find.byKey(ObjectKey(client.profiles[0]));
    expect(second.hitTestable(), findsOneWidget);
    expect(t.getSize(second).height, greaterThanOrEqualTo(48));
    expect(t.getTopLeft(second).dy, lessThan(t.getTopLeft(other).dy));
    final point = t.getCenter(second);
    await t.tapAt(point);
    await t.pump(const Duration(milliseconds: 50));
    await t.tapAt(point);
    await t.pumpAndSettle();
    expect(client.switches, [2]);
    expect(client.running, isFalse);
    expect(find.text('Second'), findsOneWidget);
    expect(find.text('Выбор сервера'), findsNothing);
    expect(find.textContaining('synthetic'), findsNothing);
    expect(find.textContaining('private-'), findsNothing);
    expect(find.text('Маршрутизация'), findsOneWidget);
  });

  testWidgets('Inline servers respect stale rows and connection locks', (
    t,
  ) async {
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    final old = client.profiles[2];
    final oldRow = find.byKey(ObjectKey(old));
    await t.dragUntilVisible(
      oldRow,
      find.byKey(const ValueKey('home-feed')),
      const Offset(0, -150),
    );
    await t.pumpAndSettle();
    expect(oldRow.hitTestable(), findsOneWidget);
    final tap = t.widget<ListTile>(oldRow).onTap!;
    client.profiles[2] = old.copyWith(uri: 'socks5://new.invalid:1080');
    tap();
    await t.pump(const Duration(milliseconds: 350));
    expect(client.switches, isEmpty);
    client.state = 'offline';
    client.notifyListeners();
    await t.pumpAndSettle();
    final other = find.byKey(ObjectKey(client.profiles.first));
    await t.dragUntilVisible(
      other,
      find.byKey(const ValueKey('home-feed')),
      const Offset(0, -150),
    );
    await t.pumpAndSettle();
    expect(t.widget<ListTile>(other).enabled, isFalse);
    expect(other.hitTestable(), findsOneWidget);
    await t.tap(other);
    await t.pumpAndSettle();
    expect(client.switches, isEmpty);
  });

  testWidgets(
    'Large feed on a narrow phone stays bounded and opens the full tab',
    (t) async {
      t.view.physicalSize = const Size(320, 568);
      t.view.devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      client.profiles.addAll([
        for (var i = 0; i < 184; i++)
          Profile(
            'socks5://server$i.invalid:1080',
            'Очень длинное название ' * 10,
            id: 'node-$i',
            subscriptionId: 'a',
          ),
      ]);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      final feed = find.byKey(const ValueKey('home-feed'));
      expect(feed, findsOneWidget);
      // Large accessibility text may leave the entire list below the fold.
      // The sixth option must still be reachable without mounting all 188.
      final sixth = find.byKey(ObjectKey(client.profiles[8]));
      expect(find.byKey(ObjectKey(client.profiles.last)), findsNothing);
      await t.dragUntilVisible(sixth, feed, const Offset(0, -180));
      await t.pumpAndSettle();
      expect(sixth.hitTestable(), findsOneWidget);
      expect(
        find.textContaining('Очень длинное').evaluate().length,
        inInclusiveRange(1, 16),
      );
      final source = find.ancestor(
        of: find.text('Серверов в подписке · 186'),
        matching: find.bySubtype<TextButton>(),
      );
      await t.dragUntilVisible(source, feed, const Offset(0, 180));
      await t.pumpAndSettle();
      expect(source.hitTestable(), findsOneWidget);
      expect(t.getSize(source).shortestSide, greaterThanOrEqualTo(48));
      await t.tap(source);
      await t.pumpAndSettle();
      final filter = find.byType(DropdownButton<String>);
      expect(t.widget<DropdownButton<String>>(filter).value, 'a');
      await t.tap(find.byType(NavigationDestination).first);
      await t.pumpAndSettle();
      final all = find.text('Все серверы · 188');
      await t.ensureVisible(all);
      await t.pumpAndSettle();
      await t.tap(all);
      await t.pumpAndSettle();
      expect(
        t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        1,
      );
      expect(t.widget<DropdownButton<String>>(filter).value, isNull);
      expect(client.switches, isEmpty);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ping measures one endpoint and automatic choice uses a fresh source batch',
    (t) async {
      await mount(t);
      expect(dials, isEmpty);
      await t.tap(find.text('Пинг'));
      await t.pumpAndSettle();
      expect(dials, ['first.invalid']);
      expect(
        find.textContaining(RegExp(r'Пинг TCP · <?[0-9]+ мс')),
        findsOneWidget,
      );
      failures.add('first.invalid');
      await autoTcp(t, twice: true);
      await t.pumpAndSettle();
      expect(dials, ['first.invalid', 'first.invalid', 'second.invalid']);
      expect(client.choices, [2]);
      expect(find.textContaining('Выбран лучший · TCP'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 350));
      failures.add('second.invalid');
      await autoTcp(t);
      await t.pumpAndSettle();
      expect(find.text('Нет доступных серверов TCP'), findsOneWidget);
      expect(client.choices, [2]);
      expect(find.textContaining('synthetic'), findsNothing);
    },
  );

  testWidgets('manual and UDP profiles stay out of subscription refreshes', (
    t,
  ) async {
    client.selected = 3;
    client.profiles.add(parseProfile('hy2://synthetic@udp.invalid:443#UDP'));
    await mount(t);
    expect(find.text('Обновить'), findsNothing);
    await autoTcp(t);
    await t.pumpAndSettle();
    expect(dials, ['manual.invalid']);
    expect(client.choices, isEmpty);
    client.selected = 4;
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('UDP · TCP не проверяется'), findsOneWidget);
    await t.tap(find.text('Пинг'));
    await t.pumpAndSettle();
    expect(dials, ['manual.invalid']);
  });

  testWidgets('late cancelled batch cannot supersede a later one', (t) async {
    await mount(t);
    failures.add('first.invalid');
    final stale = pending = Completer<Socket>();
    await autoTcp(t);
    await t.pump();
    await t.tap(find.textContaining('Отмена · TCP'));
    await t.pumpAndSettle();
    expect(cancelled, 1);
    pending = Completer<Socket>();
    await autoTcp(t);
    await t.pump();
    stale.complete(_Socket());
    await t.pumpAndSettle();
    expect(client.choices, isEmpty);
    expect(find.textContaining('Отмена · TCP'), findsOneWidget);
    pending!.complete(_Socket());
    await t.pumpAndSettle();
    expect(client.choices, [2]);
  });

  for (final change in ['selection', 'replacement', 'running', 'dispose']) {
    testWidgets('pending choice cancelled on $change', (t) async {
      await mount(t);
      failures.add('first.invalid');
      pending = Completer<Socket>();
      await autoTcp(t);
      await t.pump();
      switch (change) {
        case 'selection':
          client.selected = 0;
        case 'replacement':
          client.profiles[2] = client.profiles[2].copyWith(name: 'Changed');
        case 'running':
          client.state = 'running';
        case 'dispose':
          await t.pumpWidget(const SizedBox.shrink());
      }
      client.notifyListeners();
      await t.pumpAndSettle();
      expect(cancelled, 1);
      pending!.complete(_Socket());
      await t.pumpAndSettle();
      expect(client.choices, isEmpty);
      if (change == 'running') {
        await t.tap(find.text('Автоподбор'));
        await t.tap(find.text('Пинг'));

        await t.pumpAndSettle();
        expect(dials, ['first.invalid', 'second.invalid']);
        expect(find.textContaining('выключенном VPN'), findsOneWidget);
      }
      expect(t.takeException(), isNull);
    });
  }

  testWidgets(
    'active ping only uses native endpoint, respects changes and double tap',
    (t) async {
      client.state = 'running';
      client.status = {'activeProfile': client.profiles[1].fingerprint};
      await mount(t);
      final response = client.result = Completer<int?>();
      await t.tap(find.text('Пинг'));
      await t.tap(find.text('Пинг'));
      await t.pump();
      expect(find.text('Измеряем TCP до сервера…'), findsOneWidget);
      expect(client.activePings, 1);
      expect(dials, isEmpty);
      client.state = 'reconnecting';
      client.notifyListeners();
      await t.pump();
      response.complete(111);
      await t.pumpAndSettle();
      expect(find.textContaining('111 мс'), findsNothing);
      client.result = null;
      client.state = 'running';
      client.notifyListeners();
      await t.pump();
      await t.tap(find.text('Пинг'));
      await t.pumpAndSettle();
      expect(find.text('Пинг TCP · 18 мс'), findsOneWidget);
      client.notifyListeners();
      await t.pump();
      expect(find.text('Пинг TCP · 18 мс'), findsOneWidget);
      client.failure = 'unsupported';
      await t.tap(find.text('Пинг'));
      await t.pumpAndSettle();
      expect(find.textContaining('Пинг TCP недоступен'), findsOneWidget);
      expect(dials, isEmpty);
      expect(client.choices, isEmpty);
      expect(client.running, isTrue);
    },
  );

  testWidgets(
    'home refresh offers a preview for an incomplete feed, without another download',
    (t) async {
      await mount(t);
      await t.tap(find.text('Обновить'));
      await t.pumpAndSettle();
      await t.tap(find.text('Видны не все серверы?'));
      await t.pumpAndSettle();
      expect(find.text('Полный список Xray'), findsOneWidget);
      expect(
        t
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isTrue,
      );
      expect(client.subscriptions.first.fullXray, isFalse);
      expect(client.updates, ['a']);
      expect(dials, isEmpty);
    },
  );

  testWidgets('VPN explains a skipped check and expires the offer on edit', (
    t,
  ) async {
    client.compact = client.subscriptions.first;
    await mount(t);
    await t.tap(find.text('Обновить'));
    await t.pumpAndSettle();
    expect(
      find.textContaining('Полный список Xray не запрашивали.'),
      findsOneWidget,
    );
    await t.tap(find.text('Видны не все серверы?'));
    await t.pumpAndSettle();
    expect(
      t
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, 'Полный список Xray'),
          )
          .selected,
      isTrue,
    );
    expect(find.textContaining('private-a'), findsNothing);
    client.subscriptions[0] = client.subscriptions.first.copyWith(
      originalOnly: true,
    );
    client.notifyListeners();
    await t.pumpAndSettle();
    await t.tap(find.text('Проверить'));
    await t.pumpAndSettle();
    expect(find.textContaining('Откройте проверку заново'), findsOneWidget);
    await t.tap(find.text('Отмена'));
    await t.pumpAndSettle();
    expect(client.previews, 0);
    expect(client.updates, ['a']);
    expect(client.subscriptions.first.originalOnly, isTrue);
    expect(find.text('Видны не все серверы?'), findsNothing);
    expect(find.textContaining('не запрашивали'), findsNothing);
  });

  testWidgets('refresh remains available on a stable tunnel only', (t) async {
    client.state = 'running';
    client.status = {'activeProfile': client.profiles[1].fingerprint};
    final active = client.activeProfile;
    await mount(t);
    await t.tap(find.text('Обновить'));
    await t.pumpAndSettle();
    expect(client.updates, ['a']);
    expect(client.activeProfile, active);
    expect(client.choices, isEmpty);
    expect(find.text('Подписка обновлена · новых серверов 1'), findsOneWidget);
    client.notifyListeners();
    await t.pumpAndSettle();
    expect(find.text('Подписка обновлена · новых серверов 1'), findsOneWidget);
    for (final state in [
      'offline',
      'connecting',
      'reconnecting',
      'disconnecting',
      'running',
    ]) {
      client.state = state;
      if (state == 'running') client.updatingSubscriptions.add('a');
      client.notifyListeners();
      await t.pumpAndSettle();
      await t.tap(find.text('Обновить'));
      expect(client.updates, ['a']);
      expect(dials, isEmpty);
    }
  });

  testWidgets(
    'home refresh counts new IDs even when total unchanged and keeps failures private',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MobileApp(client: client));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('home-refresh-a')));
      await t.pumpAndSettle();
      expect(client.updates, ['a']);
      expect(
        find.text('Подписка обновлена · новых серверов 1'),
        findsOneWidget,
      );
      client.failure = 'Обновление получило меньше серверов (1 вместо 2). Проверьте ответ подписки.';
      await t.tap(find.byKey(const ValueKey('home-refresh-a')));
      await t.pumpAndSettle();
      expect(
        find.textContaining('Ответ отклонён · 1 вместо 2'),
        findsOneWidget,
      );
      const limit =
          'Файл профилей больше 4 МБ. Уменьшите число правил или профилей.';
      client.failure = limit;
      await t.tap(find.byKey(const ValueKey('home-refresh-a')));
      await t.pumpAndSettle();
      expect(find.text(limit), findsOneWidget);
      for (final failure in [
        'https://feed.invalid/private-a',
        '$limit https://feed.invalid/private-a',
      ]) {
        client.failure = failure;
        await t.tap(find.byKey(const ValueKey('home-refresh-a')));
        await t.pumpAndSettle();
        expect(find.textContaining('private-a'), findsNothing);
        expect(find.text('Не удалось обновить подписку'), findsOneWidget);
      }
    },
  );
}
