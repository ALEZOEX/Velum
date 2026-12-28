import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_quick_actions.dart';
import 'package:velum/mobile_source_commands.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      ) {
    state = 'disconnected';
    for (final id in ['a', 'b', 'udp']) {
      subscriptions.add(
        Subscription(
          id: id,
          title: 'Same provider',
          url: 'https://feed.invalid/private-$id',
        ),
      );
    }
    profiles.addAll([
      parseProfile('socks5://first.invalid:1080#First', subscriptionId: 'a'),
      parseProfile('socks5://one.invalid:1080#One', subscriptionId: 'b'),
      parseProfile('socks5://two.invalid:1080#Two', subscriptionId: 'b'),
      parseProfile(
        'hy2://synthetic@udp.invalid:443#UDP',
        subscriptionId: 'udp',
      ),
    ]);
    selected = 0;
  }

  final updates = <String>[];
  Completer<void>? gate;
  String error = '';

  @override
  Future<void> updateSubscription(String id) async {
    updates.add(id);
    await gate?.future;
    final index = subscriptions.indexWhere((s) => s.id == id);
    subscriptions[index] = subscriptions[index].copyWith(
      lastUpdated: DateTime.utc(2026),
      error: error,
    );
    notifyListeners();
    if (error.isNotEmpty) throw FormatException(error);
  }
}

void main() {
  late _Client client;
  late MobileSourceCommands commands;
  final sockets = <String, Completer<Socket>>{};
  final cancelled = <String>[];

  setUp(() {
    client = _Client();
    sockets.clear();
    cancelled.clear();
  });
  tearDown(() => client.dispose());

  Future<void> mount(WidgetTester t, {double scale = 1}) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: SizedBox(
              width: 185,
              child: SingleChildScrollView(
                child: ListenableBuilder(
                  listenable: client,
                  builder: (_, _) => MobileQuickActions(
                    client: client,
                    connect: (host, port) async {
                      final socket = sockets[host] = Completer<Socket>();
                      return ConnectionTask.fromSocket(socket.future, () {
                        cancelled.add(host);
                        socket.completeError(
                          const SocketException('cancelled'),
                        );
                      });
                    },
                    sourceHome: (actions, busy, review, value) {
                      commands = value;
                      return Column(
                        children: [
                          actions,
                          ?review,
                          if (value.feedback != null) Text(value.feedback!),
                          if (value.cancelPing != null)
                            TextButton(
                              onPressed: value.cancelPing,
                              child: const Text('Cancel'),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  testWidgets(
    'only the requested provider is pinged, with progress and no selection',
    (t) async {
      await mount(t);
      expect(find.text('Обновить'), findsNothing);
      final ping = find.widgetWithText(TextButton, 'Пинг');
      final auto = find.widgetWithText(TextButton, 'Автоподбор');
      expect(t.getTopLeft(ping).dy, t.getTopLeft(auto).dy);
      expect(t.getSize(ping).height, greaterThanOrEqualTo(48));
      final initial = commands;
      initial.ping!(client.subscriptions[1]);
      initial.refresh!(client.subscriptions.first);
      initial.ping!(client.subscriptions.first);
      await t.pump();
      expect(commands.pingingId, 'b');
      expect(commands.feedbackId, 'b');
      expect(commands.ping, isNull);
      expect(commands.refresh, isNull);
      expect(t.widget<TextButton>(ping).onPressed, isNull);
      expect(client.updates, isEmpty);
      expect(sockets.keys, unorderedEquals(['one.invalid', 'two.invalid']));
      sockets['one.invalid']!.complete(_Socket());
      await t.pump();
      expect(find.text('TCP 1 из 2'), findsOneWidget);
      sockets['two.invalid']!.completeError(const SocketException('secret'));
      await t.pumpAndSettle();
      expect(commands.pingingId, isNull);
      expect(commands.cancelPing, isNull);
      expect(commands.feedbackId, 'b');
      expect(find.text('TCP · ответили 1 из 2'), findsOneWidget);
      expect(client.selected, 0);
    },
  );

  testWidgets('cancellation is bound to the batch and app visibility', (
    t,
  ) async {
    await mount(t);
    commands.ping!(client.subscriptions[1]);
    await t.pump();
    final oldCancel = commands.cancelPing!;
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(cancelled, unorderedEquals(sockets.keys));
    commands.ping!(client.subscriptions.first);
    oldCancel();
    await t.pump();
    expect(commands.pingingId, 'a');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    expect(cancelled, contains('first.invalid'));
    expect(commands.pingingId, isNull);
    expect(commands.feedback, isNull);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets(
    'stale subscriptions, unsupported protocols and live VPN cannot dial',
    (t) async {
      await mount(t, scale: 2);
      final old = commands;
      final stale = client.subscriptions[1];
      client.subscriptions[1] = stale.copyWith();
      old.ping!(stale);
      old.refresh!(stale);
      old.ping!(client.subscriptions.last);
      await t.pump();
      expect(commands.feedbackId, 'udp');
      expect(commands.feedback, 'Нет серверов TCP');
      client.state = 'running';
      client.status = {'activeProfile': client.profiles.first.fingerprint};
      client.notifyListeners();
      await t.pump();
      expect(commands.ping, isNull);
      expect(commands.refresh, isNotNull);
      old.ping!(client.subscriptions[1]);
      expect(sockets, isEmpty);
      client.status = {'activeProfile': 'mismatch'};
      client.notifyListeners();
      await t.pump();
      expect(commands.refresh, isNull);
      old.refresh!(client.subscriptions.first);
      expect(client.updates, isEmpty);
    },
  );

  testWidgets(
    'replacing a provider or starting VPN cancels all remaining dials',
    (t) async {
      await mount(t);
      for (final vpn in [false, true]) {
        commands.ping!(client.subscriptions[1]);
        await t.pump();
        if (vpn) {
          client.state = 'running';
        } else {
          client.subscriptions[1] = client.subscriptions[1].copyWith();
        }
        client.notifyListeners();
        await t.pump();
        expect(cancelled, unorderedEquals(sockets.keys));
        expect(commands.pingingId, isNull);
        expect(commands.feedback, isNull);
        cancelled.clear();
      }
    },
  );

  testWidgets('a different provider can refresh during a stable VPN session', (
    t,
  ) async {
    client.state = 'running';
    final active = client.profiles.first.fingerprint;
    client.status = {'activeProfile': active};
    await mount(t);
    expect(find.text('Проверить HTTPS'), findsOneWidget);
    commands.refresh!(client.subscriptions[1]);
    await t.pumpAndSettle();
    expect(commands.feedbackId, 'b');
    expect(commands.feedback, 'Подписка обновлена · новых серверов 0');
    expect(commands.ping, isNull);
    expect(client.updates, ['b']);
    expect(client.activeProfile, active);
    expect(client.selected, 0);
    expect(sockets, isEmpty);
    client.subscriptions[1] = client.subscriptions[1].copyWith();
    client.notifyListeners();
    await t.pump();
    expect(commands.feedbackId, isNull);
  });

  testWidgets(
    'refresh uses provider ID and keeps errors private, selected review still works',
    (t) async {
      await mount(t);
      client.gate = Completer<void>();
      client.error = client.subscriptions[1].url;
      final initial = commands;
      initial.refresh!(client.subscriptions[1]);
      initial.ping!(client.subscriptions.first);
      initial.refresh!(client.subscriptions.first);
      await t.pump();
      expect(commands.refreshingId, 'b');
      expect(commands.refresh, isNull);
      expect(commands.ping, isNull);
      expect(client.updates, ['b']);
      expect(sockets, isEmpty);
      client.gate!.complete();
      await t.pumpAndSettle();
      expect(commands.feedbackId, 'b');
      expect(commands.feedback, 'Не удалось обновить подписку');
      expect(find.textContaining('private'), findsNothing);
      expect(client.selected, 0);
      client.error = '';
      commands.refresh!(client.subscriptions.first);
      await t.pumpAndSettle();
      expect(commands.feedbackId, isNull);
      expect(client.updates, ['b', 'a']);
      expect(find.textContaining('Подписка обновлена'), findsOneWidget);
      expect(find.text('Видны не все серверы?'), findsOneWidget);
    },
  );
}
