import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_home_servers.dart';
import 'package:velum/mobile_quick_actions.dart';
import 'package:velum/xray_subscription.dart' show subscriptionTransportDigest;

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Directory extends VelumClient {
  _Directory()
    : super.android(
        directory: Directory('unused'),
        request: (method, _) async => fail(method),
      ) {
    state = 'disconnected';
    for (final id in ['a', 'b']) {
      final rows = [
        for (final n in [1, 2])
          parseProfile(
            'socks5://$id$n.invalid:1080#Node$n',
            subscriptionId: id,
          ),
      ];
      profiles.addAll(rows);
      subscriptions.add(
        Subscription(
          id: id,
          url: 'https://$id.invalid/private',
          title: 'Source',
          autoTitle: 'Source | Авто',
          autoTransports: {subscriptionTransportDigest(rows.last.providerUri)},
        ),
      );
    }
  }

  final selectedByAuto = <Profile>[];

  @override
  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async {
    if (!allowed()) return false;
    selectedByAuto.add(target);
    selected = profiles.indexOf(target);
    notifyListeners();
    return true;
  }
}

void main() {
  late _Directory client;
  late Completer<Socket> socket;
  final contacts = <String>[];
  final second = find.byKey(const ValueKey('home-auto-b'));

  Future<void> start(WidgetTester t) async {
    contacts.clear();
    client = _Directory();
    socket = Completer<Socket>();
    addTearDown(client.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AnimatedBuilder(
            animation: client,
            builder: (_, _) => MobileQuickActions(
              client: client,
              connect: (host, _) async {
                contacts.add(host);
                return ConnectionTask.fromSocket(socket.future, () {
                  if (!socket.isCompleted) {
                    socket.completeError(const SocketException('cancelled'));
                  }
                });
              },
              sourceHome: (actions, busy, review, commands) => CustomScrollView(
                slivers: [
                  MobileHomeServers(
                    client: client,
                    selectedTile: null,
                    toolbar: actions,
                    commands: commands,
                    footer: const SizedBox.shrink(),
                    onChoose: (_) => fail('manual selection'),
                    onSource: (_) {},
                    onManage: (_) {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Source | Авто'), findsNWidgets(2));
    await t.ensureVisible(second);
    await t.pumpAndSettle();
    await t.tap(second);
    await t.pumpAndSettle();
    expect(contacts, isEmpty);
    expect(find.text('Серверов в группе Auto провайдера · 1'), findsOneWidget);
    expect(client.selected, 0);
  }

  testWidgets('same label never picks the first source or probes non-members', (
    t,
  ) async {
    await start(t);
    await t.tap(find.text('Только TCP'));
    await t.pumpAndSettle();
    expect(contacts, ['b2.invalid']);
    expect(client.selectedByAuto, isEmpty);
    socket.complete(_Socket());
    await t.pumpAndSettle();
    expect(client.selectedByAuto, [client.profiles.last]);
    expect(client.selected, 3);
    expect(client.running, isFalse);
  });

  for (final before in [true, false]) {
    testWidgets(
      'a replaced source cancels Auto ${before ? "in picker" : "during probe"}',
      (t) async {
        await start(t);
        if (!before) {
          await t.tap(find.text('Только TCP'));
          await t.pumpAndSettle();
          expect(contacts, ['b2.invalid']);
        }
        client.subscriptions[1] = client.subscriptions[1].copyWith(
          title: 'New',
        );
        client.notifyListeners();
        await t.pumpAndSettle();
        if (before) {
          await t.tap(find.text('Только TCP'));
          await t.pumpAndSettle();
          expect(contacts, isEmpty);
        } else {
          expect(socket.isCompleted, isTrue);
        }
        expect(client.selectedByAuto, isEmpty);
        expect(client.selected, 0);
        expect(client.running, isFalse);
      },
    );
  }
}
