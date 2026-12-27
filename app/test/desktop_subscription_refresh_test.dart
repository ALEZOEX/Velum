import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_connection.dart';
import 'package:velum/client.dart';

const first = 'vless://key@a.invalid:443';
const second = 'vless://key@a.invalid:444';
const source = Subscription(id: 'a', title: 'Alpha', url: 'https://a.invalid');

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super(directory: Directory('unused'), daemonRequest: request) {
    state = 'disconnected';
    subscriptions.addAll([
      source,
      const Subscription(id: 'b', title: 'Beta', url: 'https://b.invalid'),
    ]);
    profiles.addAll([
      const Profile(
        'vless://old@old.invalid:443',
        'Old',
        id: 'old',
        subscriptionId: 'a',
      ),
      const Profile(
        'vless://other@b.invalid:443',
        'Other',
        id: 'b',
        subscriptionId: 'b',
      ),
    ]);
  }

  bool skip = false;
  final incoming = [
    const Profile(first, 'A', id: '1', subscriptionId: 'a'),
    const Profile(second, 'B', id: '2', subscriptionId: 'a', latencyMs: 1),
    const Profile(
      'vless://other@A.invalid:443',
      'Alias',
      id: '3',
      subscriptionId: 'a',
    ),
    const Profile(
      'hy2://key@udp.invalid:443',
      'UDP',
      id: '4',
      subscriptionId: 'a',
    ),
    const Profile(
      '$first?type=xhttp&security=tls&alpn=h3',
      'QUIC',
      id: '5',
      subscriptionId: 'a',
    ),
  ];

  void publish() => notifyListeners();

  @override
  Future<void> updateSubscription(String id) async {
    expect(id, 'a');
    if (skip) return;
    updatingSubscriptions.add(id);
    publish();
    subscriptions[0] = source.copyWith(lastUpdated: DateTime.utc(2026));
    profiles.removeWhere((p) => p.subscriptionId == id);
    profiles.addAll(incoming);
    publish();
    updatingSubscriptions.remove(id);
    publish();
  }
}

void main() {
  late _Client client;
  final requests = <String>[];
  Completer<void>? gate;
  final check = find.text('Проверить TCP');
  final refresh = find.byTooltip('Обновить подписку');

  Future<void> mount(WidgetTester tester, {void Function()? prepare}) async {
    requests.clear();
    gate = null;
    client = _Client((path, body) async {
      final uri = body?['uri'];
      requests.add(path == 'probe' ? uri as String : path);
      await gate?.future;
      return {'ok': uri == first, 'latencyMs': 23};
    });
    addTearDown(client.dispose);
    prepare?.call();
    tester.view.physicalSize = const Size(540, 940);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArenaConnection(
            client: client,
            onImport: () {},
            onSubscriptions: () {},
            onInspect: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
  }

  testWidgets(
    'explicit check counts only fresh replies for unique TCP endpoints of Alpha',
    (tester) async {
      await mount(tester);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Alpha'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('для проверки TCP · 2'), findsOneWidget);
      expect(find.text('a.invalid:443'), findsOneWidget);
      expect(find.text('a.invalid:444'), findsOneWidget);
      final start = tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Проверить TCP'),
          )
          .onPressed!;
      start();
      start();
      await tester.pumpAndSettle();
      expect(requests, [first, second]);
      expect(find.text('Ответили по TCP · 1 из 2'), findsOneWidget);
      expect(find.text('23 мс'), findsOneWidget);
      expect(find.text('Нет ответа'), findsOneWidget);
      expect(check, findsNothing);
      expect(client.selected, 0);
    },
  );

  testWidgets('dismissal makes no probes', (tester) async {
    await mount(tester);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(requests, isEmpty);
  });

  testWidgets('skipped refresh does not offer a check', (tester) async {
    await mount(tester, prepare: () => client.skip = true);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('UDP and QUIC only', (tester) async {
    await mount(tester, prepare: () => client.incoming.removeRange(0, 3));
    expect(find.text('Нет серверов для проверки TCP.'), findsOneWidget);
    expect(check, findsNothing);
  });

  for (final change in [
    'VPN',
    'remove',
    'replace',
    'refresh',
    'profile',
    'other probe',
  ]) {
    testWidgets('stale callback after $change cannot launch probes', (
      tester,
    ) async {
      await mount(tester);
      final start = tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Проверить TCP'),
          )
          .onPressed!;
      switch (change) {
        case 'VPN':
          client.state = 'running';
        case 'remove':
          client.subscriptions.removeAt(0);
        case 'replace':
          client.subscriptions[0] = client.subscriptions[0].copyWith(
            title: 'Changed',
          );
        case 'refresh':
          client.updatingSubscriptions.add('a');
        case 'profile':
          client.profiles[1] = client.profiles[1].copyWith(name: 'Changed');
        case 'other probe':
          client.pinging = true;
      }
      client.publish();
      client.state = 'disconnected';
      client.updatingSubscriptions.clear();
      client.pinging = false;
      client.publish();
      start();
      await tester.pumpAndSettle();
      expect(check, findsNothing);
      expect(requests, isEmpty);
    });
  }

  for (final change in ['cancel', 'VPN', 'refresh']) {
    testWidgets('$change during a batch prevents further probes and results', (
      tester,
    ) async {
      await mount(
        tester,
        prepare: () {
          for (var i = 0; i < 6; i++) {
            client.incoming.add(
              Profile(
                'vless://key@extra$i.invalid:443',
                'Extra $i',
                id: 'e$i',
                subscriptionId: 'a',
              ),
            );
          }
        },
      );
      gate = Completer<void>();
      await tester.tap(check);
      await tester.pump();
      expect(requests.length, 4);
      switch (change) {
        case 'cancel':
          await tester.tap(find.text('Отмена'));
        case 'VPN':
          client.state = 'running';
        case 'refresh':
          client.updatingSubscriptions.add('a');
      }
      client.publish();
      client.updatingSubscriptions.clear();
      client.publish();
      gate!.complete();
      await tester.pumpAndSettle();
      expect(requests.length, 4);
      expect(find.textContaining('Ответили по TCP'), findsNothing);
      expect(client.pinging, isFalse);
    });
  }
}
