import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_servers.dart';
import 'package:velum/client.dart';

class _TcpClient extends VelumClient {
  final batches = <List<int>?>[];
  final activations = <int>[];
  late final selection = Completer<void>();
  late var replies = Completer<Map<int, int?>>();

  @override
  Future<void> pingProfiles([List<int>? indices]) async {
    batches.add(indices);
    pinging = true;
    notifyListeners();
    final results = await replies.future;
    for (final entry in results.entries) {
      profiles[entry.key] = profiles[entry.key].copyWith(
        latencyMs: entry.value,
        clearLatency: entry.value == null,
        lastChecked: DateTime.utc(2026, 1, batches.length),
      );
    }
    pinging = false;
    notifyListeners();
  }

  @override
  Future<void> activateProfile(int index) async {
    activations.add(index);
    await selection.future;
    selected = index;
    notifyListeners();
  }
}

void main() {
  late _TcpClient client;
  final probe = find.byTooltip('Проверить TCP в текущем списке');
  final field = find.byType(TextField);

  setUp(() {
    client = _TcpClient()..state = 'disconnected';
    for (final (i, name) in [
      'West',
      'East UDP',
      'East nonfavorite',
      'East slow',
      'East fast',
      'East cached',
    ].indexed) {
      final scheme = i == 1 ? 'hy2' : 'trojan';
      client.profiles.add(
        Profile(
          '$scheme://fake@192.0.2.${i + 1}:443',
          name,
          id: 'node-$i',
          favorite: i != 2,
          latencyMs: 1,
          lastChecked: DateTime.utc(2025),
        ),
      );
    }
  });
  tearDown(() => client.dispose());

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaServers(
            client: client,
            onImport: () {},
            onInspect: (_) {},
            onSubscriptions: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'TCP respects search and favorites and needs an explicit choice',
    (tester) async {
      await mount(tester);
      await tester.tap(find.text('Избранное'));
      await tester.enterText(field, 'east');
      await tester.pumpAndSettle();
      expect(find.text('Выбрать'), findsNothing);
      await tester.tap(probe);
      await tester.tap(probe);
      await tester.pump();
      expect(client.batches, [
        [3, 4, 5],
      ]);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await tester.tap(find.byTooltip('Идёт проверка TCP').last);
      expect(client.batches, hasLength(1));

      // The last row still carries a faster measurement from an older batch.
      client.replies.complete({3: 89, 4: 15});
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('Лучший пинг TCP · 15 мс · East fast'), findsOneWidget);
      expect(client.activations, isEmpty);
      expect(client.selected, 0);
      await tester.enterText(field, 'slow');
      await tester.pumpAndSettle();
      expect(find.text('Лучший пинг TCP · 89 мс · East slow'), findsOneWidget);
      await tester.enterText(field, 'east');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Выбрать'));
      await tester.tap(find.text('Выбрать'));
      await tester.pump();
      expect(client.activations, [4]);
      client.selection.complete();
      await tester.pumpAndSettle();
      expect(client.selected, 4);
      expect(client.running, isFalse);
      expect(find.text('Выбран'), findsOneWidget);
    },
  );

  testWidgets('group checks exclude other sources and discard old results', (
    tester,
  ) async {
    client.subscriptions.add(
      const Subscription(id: 's', url: 'https://example.test', title: 'Nodes'),
    );
    client.profiles[3] = client.profiles[3].copyWith(subscriptionId: 's');
    client.state = 'running';
    await mount(tester);
    final groupProbe = find.byTooltip('Проверить TCP в группе').first;
    await tester.tap(groupProbe);
    client.replies.complete({3: 0});
    await tester.pumpAndSettle();
    expect(client.batches.single, [3]);
    expect(client.activations, isEmpty);
    expect(find.text('Переключиться'), findsOneWidget);
    client.replies = Completer();
    await tester.tap(groupProbe);
    client.replies.complete({3: null});
    await tester.pumpAndSettle();
    expect(find.text('TCP · нет ответов'), findsOneWidget);
    expect(find.text('Переключиться'), findsNothing);
    expect(client.activations, isEmpty);
  });

  testWidgets('a refresh cannot redirect an explicit choice', (tester) async {
    await mount(tester);
    await tester.tap(probe);
    client.replies.complete({3: 12, 4: 5});
    await tester.pumpAndSettle();
    expect(find.text('Выбрать'), findsOneWidget);
    // Simulate an update after layout but before the tap reaches the row.
    client.profiles[4] = client.profiles[4].copyWith(
      uri: 'trojan://fake@192.0.2.77:443',
    );
    await tester.tap(find.text('Выбрать'));
    expect(client.activations, isEmpty);
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('Лучший пинг TCP · 12 мс · East slow'), findsOneWidget);
  });

  testWidgets('sorting is explicit and reversible without ping or activation', (
    tester,
  ) async {
    client.profiles
      ..clear()
      ..addAll([
        const Profile('socks5://192.0.2.1:443', 'West', id: 'west'),
        const Profile('socks5://192.0.2.2:443', 'East', id: 'east'),
      ]);
    await mount(tester);
    Future<void> openSort(String current) async {
      await tester.tap(find.byTooltip('Сортировка · $current'));
      await tester.pumpAndSettle();
      final marked = tester
          .widgetList<CheckedPopupMenuItem<String>>(
            find.byType(CheckedPopupMenuItem<String>),
          )
          .where((row) => row.checked);
      expect((marked.single.child as Text).data, current);
    }

    bool westFirst() =>
        tester.getTopLeft(find.text('West')).dy <
        tester.getTopLeft(find.text('East')).dy;

    await openSort('Исходный порядок');
    expect(westFirst(), isTrue);
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По имени'),
    );
    await tester.pumpAndSettle();
    expect(westFirst(), isFalse);
    await openSort('По имени');
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
    await tester.pumpAndSettle();
    expect(westFirst(), isTrue);
    expect(find.text('Проверить задержку TCP'), findsOneWidget);
    client.profiles[1] = client.profiles[1].copyWith(latencyMs: 43);
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(westFirst(), isFalse);
    expect(find.text('Проверить задержку TCP'), findsNothing);
    await openSort('По задержке TCP');
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'Исходный порядок'),
    );
    await tester.pumpAndSettle();
    expect(westFirst(), isTrue);
    expect(client.batches, isEmpty);
    expect(client.activations, isEmpty);
    expect(client.profiles.map((profile) => profile.id), ['west', 'east']);
  });

  testWidgets(
    'unmeasured order offers a manual TCP probe of visible rows only',
    (tester) async {
      client.profiles
        ..clear()
        ..addAll([
          const Profile('socks5://192.0.2.1:443', 'West', id: 'w'),
          const Profile('socks5://192.0.2.2:443', 'East', id: 'e'),
          const Profile('hy2://fake@192.0.2.3:443', 'East UDP', id: 'u'),
        ]);
      await mount(tester);
      await tester.enterText(field, 'East');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Сортировка · Исходный порядок'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
      );
      await tester.pumpAndSettle();
      expect(client.batches, isEmpty);
      await tester.tap(find.text('Проверить задержку TCP'));
      await tester.pump();
      expect(client.batches.single, [1]);
      expect(find.text('Проверить задержку TCP'), findsNothing);
      client.replies.complete({1: null});
      await tester.pumpAndSettle();
      expect(find.text('TCP · нет ответов'), findsOneWidget);
      expect(client.activations, isEmpty);
      await tester.enterText(field, 'UDP');
      await tester.pumpAndSettle();
      expect(find.text('Проверить задержку TCP'), findsNothing);
    },
  );

  testWidgets('cached WireGuard time cannot outrank a TCP reply', (
    tester,
  ) async {
    client.profiles
      ..clear()
      ..addAll([
        const Profile(
          'wireguard://192.0.2.1:443/QQ',
          'Tunnel',
          id: 'wg',
          favorite: true,
          latencyMs: 1,
        ),
        const Profile(
          'socks5://192.0.2.1:443',
          'Proxy',
          id: 'tcp',
          favorite: true,
          latencyMs: 25,
        ),
      ]);
    await mount(tester);
    await tester.tap(find.text('Избранное'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Сортировка · Исходный порядок'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<String>, 'По задержке TCP'),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('Proxy')).dy,
      lessThan(tester.getTopLeft(find.text('Tunnel')).dy),
    );
    expect(find.text('1 мс'), findsNothing);
    await tester.tap(probe);
    await tester.pump();
    expect(client.batches.single, [1]);
    client.replies.complete({1: 20});
    await tester.pumpAndSettle();
    expect(find.text('Лучший пинг TCP · 20 мс · Proxy'), findsOneWidget);
    expect(client.activations, isEmpty);
  });

  testWidgets('empty and UDP-only filters cannot start probes', (tester) async {
    await mount(tester);
    for (final query in ['udp', 'nothing']) {
      await tester.enterText(field, query);
      await tester.pumpAndSettle();
      expect(find.text('1 мс'), findsNothing);
      final tooltip = query == 'udp'
          ? 'Серверы используют UDP и пропускаются при проверке TCP'
          : 'Нет серверов для проверки TCP';
      await tester.tap(find.byTooltip(tooltip).first);
    }
    expect(client.batches, isEmpty);
  });
}
