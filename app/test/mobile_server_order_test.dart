import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_probes.dart';
import 'package:velum/mobile_servers.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      ) {
    state = 'disconnected';
  }

  int filterCalls = 0;
  void tick() => notifyListeners();

  @override
  List<Profile> filteredProfiles({
    String query = '',
    String? subscriptionId,
    bool favoritesOnly = false,
    String sort = 'name',
  }) {
    filterCalls++;
    return super.filteredProfiles(
      query: query,
      subscriptionId: subscriptionId,
      favoritesOnly: favoritesOnly,
      sort: sort,
    );
  }
}

Widget _screen(_Client client, {MobileTcpConnect? connect}) => MaterialApp(
  theme: arenaTheme(Brightness.dark),
  home: Scaffold(
    body: ListenableBuilder(
      listenable: client,
      builder: (_, _) => MobileServers(
        client: client,
        connect: connect,
        onSelected: () {},
        onImport: () => fail('Unexpected import'),
      ),
    ),
  ),
);

void main() {
  const beta = Profile('hy2://test@b.invalid:443', 'Beta', id: 'b');
  const alpha = Profile(
    'hy2://test@a.invalid:443',
    'Alpha',
    id: 'a',
    favorite: true,
  );

  testWidgets('Status ticks and search reuse one order across 193 servers', (
    t,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    client.profiles.addAll([
      beta,
      alpha,
      for (var i = 0; i < 191; i++)
        Profile('hy2://test@n$i.invalid:443', 'Node $i', id: 'n$i'),
    ]);
    await t.pumpWidget(_screen(client));
    expect(
      t.getTopLeft(find.text('Alpha')).dy,
      lessThan(t.getTopLeft(find.text('Beta')).dy),
    );
    for (var i = 0; i < 20; i++) {
      client.selected = i % 2;
      client.tick();
      await t.pump(const Duration(seconds: 3));
      expect(
        t.widget<ListTile>(find.widgetWithText(ListTile, 'Alpha')).selected,
        i.isOdd,
      );
    }
    for (final query in ['alp', 'alph', 'beta', '']) {
      await t.enterText(find.byType(TextField), query);
      await t.pumpAndSettle();
      expect(
        find.text('Alpha'),
        query == 'beta' ? findsNothing : findsOneWidget,
      );
      expect(
        find.text('Beta'),
        query.startsWith('al') ? findsNothing : findsOneWidget,
      );
    }
    expect(client.filterCalls, 1);
    await t.tap(find.byTooltip('Только избранные'));
    await t.pumpAndSettle();
    expect(find.text('Beta'), findsNothing);
    expect(find.text('Alpha'), findsOneWidget);
    expect(client.filterCalls, 2);
    client.profiles[0] = beta.copyWith(name: 'Bravo', favorite: true);
    client.tick();
    await t.pumpAndSettle();
    expect(find.text('Bravo'), findsOneWidget);
    expect(client.filterCalls, 3);
  });

  testWidgets('New TCP results reorder rows without refiltering', (t) async {
    final client = _Client()
      ..profiles.addAll(const [
        Profile('socks5://a.invalid:1080', 'Alpha', id: 'a'),
        Profile('socks5://b.invalid:1080', 'Beta', id: 'b'),
      ]);
    addTearDown(client.dispose);
    late String slowHost;
    late Completer<Socket> pending;
    Future<ConnectionTask<Socket>> connect(String host, int port) async {
      final socket = host == slowHost
          ? pending.future
          : Future<Socket>.value(_Socket());
      return ConnectionTask.fromSocket(socket, () {});
    }

    await t.pumpWidget(_screen(client, connect: connect));
    await t.tap(find.byTooltip('Сортировка'));
    await t.pumpAndSettle();
    await t.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
    await t.pumpAndSettle();
    final calls = client.filterCalls;
    double top(String name) =>
        t.getTopLeft(find.widgetWithText(ListTile, name)).dy;

    for (final (host, first, second) in [
      ('a.invalid', 'Beta', 'Alpha'),
      ('b.invalid', 'Alpha', 'Beta'),
    ]) {
      slowHost = host;
      pending = Completer<Socket>();
      await t.tap(find.text('Пинг TCP'));
      await t.pump();
      expect(top(second), lessThan(top(first)));
      // Stopwatch uses real time. Let the fast socket finish before
      // releasing the first dial so the millisecond readings cannot tie.
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      pending.complete(_Socket());
      await t.pumpAndSettle();
      expect(find.text('Ответили 2'), findsOneWidget);
      expect(top(first), lessThan(top(second)));
      expect(client.filterCalls, calls);
    }
  });

  testWidgets('Losing the selected source restores all servers', (t) async {
    const source = Subscription(
      id: 'feed',
      title: 'Feed',
      url: 'https://feed.invalid',
    );
    final client = _Client()
      ..subscriptions.add(source)
      ..profiles.addAll([alpha.copyWith(subscriptionId: 'feed'), beta]);
    addTearDown(client.dispose);
    await t.pumpWidget(_screen(client));
    final picker = t.widget<DropdownButton<String>>(
      find.byType(DropdownButton<String>),
    );
    picker.onChanged!('feed');
    await t.pumpAndSettle();
    expect(find.text('Beta'), findsNothing);
    expect(find.text('Alpha'), findsOneWidget);
    client.subscriptions.clear();
    client.tick();
    await t.pumpAndSettle();
    expect(find.text('Beta'), findsOneWidget);
    client.subscriptions.add(source);
    client.tick();
    await t.pumpAndSettle();
    expect(find.text('Beta'), findsNothing);
    expect(client.filterCalls, 4);
  });

  testWidgets(
    'Original order follows replacements, empty lists and client changes',
    (t) async {
      final client = _Client()..profiles.addAll([beta, alpha]);
      addTearDown(client.dispose);
      await t.pumpWidget(_screen(client));
      await t.tap(find.byTooltip('Сортировка'));
      await t.pumpAndSettle();
      await t.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'Исходный порядок'),
      );
      await t.pumpAndSettle();
      expect(
        t.getTopLeft(find.text('Beta')).dy,
        lessThan(t.getTopLeft(find.text('Alpha')).dy),
      );
      client.profiles
        ..clear()
        ..addAll([alpha, beta]);
      client.tick();
      await t.pumpAndSettle();
      expect(
        t.getTopLeft(find.text('Alpha')).dy,
        lessThan(t.getTopLeft(find.text('Beta')).dy),
      );
      client.profiles.clear();
      client.tick();
      await t.pumpAndSettle();
      expect(find.text('Нет серверов'), findsOneWidget);
      client.profiles.addAll([alpha, beta]);
      client.tick();
      await t.pumpAndSettle();
      expect(find.text('Beta'), findsOneWidget);
      expect(client.filterCalls, 4);
      final replacement = _Client()..profiles.addAll([alpha, beta]);
      addTearDown(replacement.dispose);
      await t.pumpWidget(_screen(replacement));
      expect(replacement.filterCalls, 1);
    },
  );
}
