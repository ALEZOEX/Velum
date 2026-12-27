import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_quick_actions.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) => fail('Unexpected platform call: $method'),
      ) {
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

  final choices = <int>[];
  final updates = <String>[];
  String failure = '';
  int activePings = 0;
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
        final button = find.widgetWithText(TextButton, label);
        if (size.width == 320 || size.width > size.height) {
          await t.ensureVisible(button);
          await t.pumpAndSettle();
        }
        expect(button.hitTestable(), findsOneWidget);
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
      await t.tap(find.text('Автоподбор'));
      await t.tap(find.text('Автоподбор'));
      await t.pumpAndSettle();
      expect(dials, ['first.invalid', 'first.invalid', 'second.invalid']);
      expect(client.choices, [2]);
      expect(find.textContaining('Выбран лучший · TCP'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 350));
      failures.add('second.invalid');
      await t.tap(find.text('Автоподбор'));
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
    await t.tap(find.text('Автоподбор'));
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
    await t.tap(find.text('Автоподбор'));
    await t.pump();
    await t.tap(find.textContaining('Отмена · TCP'));
    await t.pumpAndSettle();
    expect(cancelled, 1);
    pending = Completer<Socket>();
    await t.tap(find.text('Автоподбор'));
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
      await t.tap(find.text('Автоподбор'));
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
      expect(t.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
      expect(client.subscriptions.first.fullXray, isFalse);
      expect(client.updates, ['a']);
      expect(dials, isEmpty);
    },
  );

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
      await t.tap(find.text('Обновить'));
      await t.pumpAndSettle();
      expect(client.updates, ['a']);
      expect(
        find.text('Подписка обновлена · новых серверов 1'),
        findsOneWidget,
      );
      client.failure = 'Обновление получило меньше серверов (1 вместо 2). Проверьте ответ подписки.';
      await t.tap(find.text('Обновить'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('Ответ отклонён · 1 вместо 2'),
        findsOneWidget,
      );
      client.failure = 'https://feed.invalid/private-a';
      await t.tap(find.text('Обновить'));
      await t.pumpAndSettle();
      expect(find.textContaining('private-a'), findsNothing);
      expect(find.text('Не удалось обновить подписку'), findsOneWidget);
    },
  );
}
