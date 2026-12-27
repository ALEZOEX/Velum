import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_servers.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected Android command'),
      ) {
    state = 'disconnected';
    for (final id in ['a', 'b']) {
      subscriptions.add(
        Subscription(id: id, title: 'Source $id', url: 'https://$id.invalid'),
      );
    }
    profiles.addAll([
      parseProfile('socks5://manual.invalid:1080#Manual'),
      parseProfile('socks5://other.invalid:1080#Other', subscriptionId: 'b'),
      parseProfile('socks5://one.invalid:1080#First', subscriptionId: 'a'),
      parseProfile('socks5://two.invalid:1080#Second', subscriptionId: 'a'),
      parseProfile('socks5://extra.invalid:1080#Extra', subscriptionId: 'a'),
      parseProfile('hy2://test@udp.invalid:443#UDP', subscriptionId: 'a'),
    ]);
  }

  bool hasGroup = true;
  Completer<void>? queued;
  int saves = 0;

  @override
  List<Profile> providerAutoCandidates(Subscription source) => [
    if (hasGroup)
      for (final p in profiles)
        if (p.subscriptionId == source.id && p.name != 'Extra') p,
  ];

  @override
  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async {
    await queued?.future;
    if (!allowed()) return false;
    expect(source, profiles[selected]);
    saves++;
    selected = profiles.indexOf(target);
    notifyListeners();
    return true;
  }

  @override
  Future<void> activateProfile(int index) => fail('Unexpected manual switch');
}

void main() {
  late _Client client;
  final tasks = <String, Completer<Socket>>{};
  var selections = 0;

  setUp(() {
    client = _Client();
    selections = 0;
    tasks.clear();
    addTearDown(client.dispose);
  });

  Future<void> mount(WidgetTester t, {bool picker = false}) async {
    t.view.physicalSize = const Size(320, 760);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileServers(
              client: client,
              quickPick: picker,
              initialSubscriptionId: picker ? 'a' : null,
              onSelected: () => selections++,
              onImport: () => fail('Unexpected import'),
              connect: (host, port) async {
                final task = tasks[host] = Completer<Socket>();
                return ConnectionTask.fromSocket(task.future, () {
                  task.completeError(const SocketException('cancelled'));
                });
              },
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(tasks, isEmpty);
  }

  Future<void> start(WidgetTester t) async {
    await t.tap(find.text('Авто').first);
    await t.pump();
    expect(tasks.keys, unorderedEquals(['one.invalid', 'two.invalid']));
    expect(find.text('Стоп · 0/2'), findsOneWidget);
  }

  for (final picker in [true, false]) {
    testWidgets('only dials provider members, picker=$picker', (t) async {
      await mount(t, picker: picker);
      expect(find.text('Авто'), findsNWidgets(picker ? 1 : 2));
      expect(find.text('Профилей 2 · №1 Source a'), findsOneWidget);
      expect(
        find.byType(ListTile).first.evaluate().single.widget,
        isA<ListTile>().having(
          (w) => (w.title as Text).data,
          'first row',
          'Авто',
        ),
      );
      await start(t);
      tasks['one.invalid']!.completeError(const SocketException('offline'));
      tasks['two.invalid']!.complete(_Socket());
      await t.pumpAndSettle();
      expect((client.selected, client.saves, selections), (3, 1, 1));
      expect(client.running, isFalse);
    });
  }

  testWidgets('stop cancels the group and keeps the previous choice', (
    t,
  ) async {
    await mount(t, picker: true);
    await start(t);
    await t.tap(find.text('Стоп · 0/2'));
    await t.pumpAndSettle();
    expect(tasks.values.every((task) => task.isCompleted), isTrue);
    expect((client.selected, client.saves, selections), (0, 0, 0));
    expect(find.textContaining('не ответил'), findsNothing);
  });

  testWidgets('revalidates membership before a queued save', (t) async {
    client.queued = Completer<void>();
    await mount(t);
    await start(t);
    for (final task in tasks.values) {
      task.complete(_Socket());
    }
    await t.pumpAndSettle();
    expect(find.text('Сохранение выбора…'), findsOneWidget);
    client.hasGroup = false;
    client.queued!.complete();
    await t.pumpAndSettle();
    expect((client.selected, client.saves, selections), (0, 0, 0));
    expect(find.text('Авто'), findsNothing);
  });

  testWidgets('failure leaves selection unchanged', (t) async {
    await mount(t);
    await start(t);
    for (final task in tasks.values) {
      task.completeError(const SocketException('offline'));
    }
    await t.pumpAndSettle();
    expect(find.text('Ни один сервер не ответил по TCP'), findsOneWidget);
    expect((client.selected, client.saves, selections), (0, 0, 0));
  });

  testWidgets('a new search cancels a measurement and hides auto', (t) async {
    await mount(t);
    await start(t);
    await t.enterText(find.byType(TextField), 'Manual');
    await t.pumpAndSettle();
    expect(tasks.values.every((task) => task.isCompleted), isTrue);
    expect(find.text('Авто'), findsNothing);
    expect((client.selected, client.saves, selections), (0, 0, 0));
  });

  for (final busy in [true, false]) {
    testWidgets('disabled when busy or connected, busy=$busy', (t) async {
      client.busy = busy;
      if (!busy) client.state = 'running';
      await mount(t);
      await t.tap(find.text('Авто').first);
      await t.pumpAndSettle();
      expect(tasks, isEmpty);
    });
  }
}
