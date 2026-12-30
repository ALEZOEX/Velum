import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_recent_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected service request'),
      ) {
    state = 'disconnected';
    for (final source in ['first', 'second']) {
      subscriptions.add(
        Subscription(
          id: source,
          title: 'Север',
          url: 'https://feed.invalid/private-$source',
        ),
      );
    }
    for (var n = 0; n < 193; n++) {
      profiles.add(
        Profile(
          'trojan://not-a-real-password@host-$n.invalid:443?sni=front-$n.invalid',
          'Сервер $n',
          id: 'id-$n',
          subscriptionId: n == 0 ? 'first' : 'second',
        ),
      );
    }
  }

  final choices = <int>[];

  void commit(int index) {
    selected = index;
    if (running) status = {'activeProfile': profiles[index].fingerprint};
    notifyListeners();
  }

  @override
  Future<void> activateProfile(int index) async {
    choices.add(index);
    commit(index);
  }
}

void main() {
  setUpAll(() async {
    for (final (family, fonts) in [
      (
        'ArenaSans',
        ['assets/fonts/NotoSans-Regular.ttf', 'assets/fonts/NotoSans-Bold.ttf'],
      ),
      ('ArenaMono', ['assets/fonts/NotoSansMono-Regular.ttf']),
      ('MaterialIcons', ['fonts/MaterialIcons-Regular.otf']),
    ]) {
      final loader = FontLoader(family);
      for (final font in fonts) {
        loader.addFont(rootBundle.load(font));
      }
      await loader.load();
    }
  });

  late _Client client;
  setUp(() {
    client = _Client();
    addTearDown(client.dispose);
  });

  test(
    'Keeps five previous choices, ignores provisional and failed switches',
    () {
      final recent = MobileRecentServers(client);
      addTearDown(recent.dispose);
      for (final i in [3, 5, 6, 9, 15, 5, 116]) {
        client.commit(i);
      }
      final expected = [5, 15, 9, 6, 3].map((i) => client.profiles[i]).toList();
      expect(recent.previous, expected);
      client.state = 'running';
      client.commit(116);
      client.busy = true;
      client.selected = 191;
      client.notifyListeners();
      client.busy = false;
      client.notifyListeners();
      expect(client.activeProfileMismatch, isTrue);
      client.commit(116);
      expect(recent.previous, expected);
      recent.clear();
      expect(recent.previous, isEmpty);
      client.commit(5);
      expect(recent.previous, [client.profiles[116]]);
      expect(client.choices, isEmpty);
    },
  );

  test(
    'Resolves reorders, drops deleted sources and replacement credentials',
    () {
      final recent = MobileRecentServers(client);
      addTearDown(recent.dispose);
      final original = client.profiles.first;
      client.commit(117);
      client.commit(192);
      client.profiles.insert(2, client.profiles.removeAt(117));
      client.notifyListeners();
      expect(recent.previous, [client.profiles[2], original]);
      client.profiles[2] = Profile(
        client.profiles[2].uri.replaceFirst('not-a-real-password', 'new'),
        client.profiles[2].name,
        id: client.profiles[2].id,
        subscriptionId: 'second',
      );
      client.notifyListeners();
      expect(recent.previous, [original]);
      client.subscriptions.removeAt(0);
      client.profiles.removeAt(0);
      client.commit(191);
      expect(recent.previous, isEmpty);
      client.profiles.add(original);
      client.notifyListeners();
      expect(recent.previous, isEmpty);
    },
  );

  test('Recent servers survive a label change but disappear on SNI change', () {
    final recent = MobileRecentServers(client);
    addTearDown(recent.dispose);
    final original = client.profiles.first;
    client.commit(2);
    final renamed = original.copyWith(
      name: 'Новое название',
      uri: '${original.uri}#new',
    );
    client.profiles[0] = renamed;
    client.notifyListeners();
    expect(recent.previous, [renamed]);
    client.profiles[0] = renamed.copyWith(
      uri: renamed.uri.replaceFirst('front-0.invalid', 'changed.invalid'),
    );
    client.notifyListeners();
    expect(recent.previous, isEmpty);
  });

  test('Without a stable id, labels still distinguish two aliases', () {
    final original = client.profiles[0];
    client.profiles[0] = Profile(
      '${original.uri}#A',
      'A',
      subscriptionId: 'first',
    );
    final recent = MobileRecentServers(client);
    addTearDown(recent.dispose);
    client.commit(2);
    client.profiles[0] = Profile(
      '${original.uri}#B',
      'B',
      subscriptionId: 'first',
    );
    client.notifyListeners();
    expect(recent.previous, isEmpty);
  });

  final history = find.byTooltip('Недавние серверы');
  final sheet = find.byKey(const ValueKey('recent-servers'));
  Finder inside(Finder target) => find.descendant(of: sheet, matching: target);

  Future<void> mount(WidgetTester t, {bool compact = false}) async {
    t.view.physicalSize = compact ? const Size(320, 568) : const Size(390, 844);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = compact ? 2 : 1;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    expect(history, findsNothing);
  }

  testWidgets('Recent servers show previous locations without credentials', (
    t,
  ) async {
    client.profiles.removeRange(3, client.profiles.length);
    const locations = ['Хельсинки', 'Стокгольм', 'Осло'];
    for (var i = 0; i < locations.length; i++) {
      client.profiles[i] = client.profiles[i].copyWith(name: locations[i]);
    }
    client.subscriptions[1] = client.subscriptions[1].copyWith(
      title: 'Балтика',
    );
    await mount(t);
    client.commit(1);
    client.commit(2);
    await t.pumpAndSettle();
    await t.tap(history);
    await t.pumpAndSettle();
    for (final name in locations.take(2)) {
      expect(inside(find.text(name)).hitTestable(), findsOneWidget);
    }
    expect(
      find.textContaining(RegExp('private-|not-a-real-password')),
      findsNothing,
    );
    if (Platform.isLinux) {
      await expectLater(
        find.byType(MobileApp),
        matchesGoldenFile('goldens/mobile-recent-servers.png'),
      );
    }
  });

  testWidgets('Switch back across tabs and providers, once, while connected', (
    t,
  ) async {
    client.state = 'running';
    client.commit(0);
    await mount(t);
    await t.tap(find.byType(NavigationDestination).at(1));
    await t.pumpAndSettle();
    client.commit(192);
    await t.tap(find.byType(NavigationDestination).first);
    await t.pumpAndSettle();
    expect(history.hitTestable(), findsOneWidget);
    expect(t.getSize(history).shortestSide, greaterThanOrEqualTo(48));
    await t.tap(history);
    await t.pumpAndSettle();
    expect(inside(find.text('№1 Север')), findsOneWidget);
    expect(inside(find.text('Сервер 192')), findsNothing);
    expect(inside(find.textContaining('private-')), findsNothing);
    expect(inside(find.textContaining('not-a-real-password')), findsNothing);
    final point = t.getCenter(inside(find.text('Сервер 0')));
    await t.tapAt(point);
    await t.tapAt(point);
    await t.pumpAndSettle();
    expect(client.choices, [0]);
    expect(client.selected, 0);
    expect(client.activeProfileMismatch, isFalse);
    expect(sheet, findsNothing);
  });

  testWidgets('At 200% stale taps after refresh cannot choose a replacement', (
    t,
  ) async {
    await mount(t, compact: true);
    client.commit(192);
    await t.pumpAndSettle();
    await t.tap(history);
    await t.pumpAndSettle();
    final stale = t.widget<ListTile>(
      inside(find.byKey(ObjectKey(client.profiles.first))),
    );
    client.profiles[0] = const Profile(
      'socks://other.invalid:444',
      'Сервер 0',
      id: 'id-0',
      subscriptionId: 'first',
    );
    client.notifyListeners();
    stale.onTap!();
    await t.pumpAndSettle();
    expect(inside(find.text('Предыдущие серверы недоступны')), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(history, findsNothing);
    expect(client.choices, isEmpty);
    expect(client.selected, 192);
    expect(t.takeException(), isNull);
  });

  testWidgets('Clearing the session list leaves profiles and selection alone', (
    t,
  ) async {
    await mount(t);
    client.commit(72);
    await t.pumpAndSettle();
    await t.tap(history);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Очистить список недавних'));
    await t.pumpAndSettle();
    expect(history, findsNothing);
    expect(sheet, findsNothing);
    expect(client.profiles, hasLength(193));
    expect(client.selected, 72);
    expect(client.choices, isEmpty);
  });
}
