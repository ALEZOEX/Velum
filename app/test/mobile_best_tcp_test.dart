import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_probes.dart';
import 'package:velum/mobile_servers.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client(Directory directory)
    : super.android(
        directory: directory,
        request: (_, _) => throw StateError('Unexpected platform request'),
      ) {
    state = 'disconnected';
  }

  final attempts = <int>[];
  final _pending = Completer<void>();

  @override
  Future<void> activateProfile(int index) {
    attempts.add(index);
    return _pending.future;
  }

  // Hold the real write until both taps have reached the widget.
  Future<void> commit() async {
    await super.activateProfile(attempts.single);
    _pending.complete();
  }
}

void main() {
  late _Client client;
  late Directory directory;
  final failures = <String>{};

  Future<ConnectionTask<Socket>> connect(String host, int port) async {
    if (failures.contains(host)) throw const SocketException('unavailable');
    return ConnectionTask.fromSocket(Future<Socket>.value(_Socket()), () {});
  }

  setUp(() {
    directory = Directory.systemTemp.createTempSync('velum-tcp-');
    failures.clear();
    client = _Client(directory);
  });
  tearDown(() {
    client.dispose();
    directory.deleteSync(recursive: true);
  });

  testWidgets('only a tap saves the best visible favorite once at 320dp', (
    tester,
  ) async {
    client.profiles.addAll([
      parseProfile('socks5://a.invalid:1080#Other').copyWith(favorite: true),
      parseProfile('http://a.invalid:1080#NordA'),
      parseProfile('trojan://fake@a.invalid:1080#NordB')
          .copyWith(favorite: true),
      parseProfile('socks5://b.invalid:1080#NordC').copyWith(favorite: true),
    ]);
    failures.add('b.invalid');
    var navigations = 0;
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileServers(
              client: client,
              onSelected: () => navigations++,
              onImport: () => fail('Unexpected import'),
              connect: connect,
            ),
          ),
        ),
      ),
    );
    final pick = find.text('Выбрать по пингу TCP');
    expect(pick, findsNothing);
    await tester.tap(find.text('Пинг TCP'));
    await tester.pumpAndSettle();
    expect(find.text('Уже выбран · лучший пинг TCP'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Nord');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Только избранные'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(OutlinedButton, 'NordB'), findsOneWidget);
    expect(client.attempts, isEmpty);
    expect(client.selected, 0);
    expect(navigations, 0);

    await Scrollable.ensureVisible(tester.element(pick), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(pick);
    await tester.tap(pick);
    await tester.pump();
    expect(client.attempts, [2]);
    expect(navigations, 0);
    await tester.runAsync(client.commit);
    await tester.pumpAndSettle();
    expect(client.selected, 2);
    final saved = File('${directory.path}/profiles.json').readAsStringSync();
    expect(jsonDecode(saved)['selected'], 2);
    expect(navigations, 1);
    expect(tester.takeException(), isNull);
  });

  test(
    'recommendations never fall back to earlier or incomplete runs',
    () async {
      final slow = parseProfile('socks5://slow.invalid:1080#Alpha');
      final fast = parseProfile('socks5://fast.invalid:1080#Beta');
      final udp = parseProfile('hy2://synthetic@fast.invalid:1080#Gamma');
      client.profiles.addAll([slow, fast, udp]);
      final pending = Completer<Socket>();
      var hold = true;
      final probes = MobileProbes(
        client,
        connect: (host, port) async {
          if (hold && host == slow.server) {
            return ConnectionTask.fromSocket(pending.future, () {});
          }
          return connect(host, port);
        },
      );
      addTearDown(probes.dispose);
      final run = probes.start(client.profiles);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(probes.completed, 1);
      expect(probes.best(client.profiles), isNull);
      pending.complete(_Socket());
      await run;
      expect(probes.best(client.profiles), fast);
      expect(probes.best([udp]), isNull);

      hold = false;
      await probes.start([slow]);
      expect(probes.best(client.profiles), slow);
      expect(probes.best([fast]), isNull);
      expect(
        probes.best([slow.copyWith(uri: 'socks5://new.invalid:1080')]),
        isNull,
      );
      failures.add(slow.server);
      await probes.start([slow]);
      expect(probes.best(client.profiles), isNull);
      expect(probes.label(fast), isNotNull);

      await probes.start([fast]);
      final nextPage = MobileProbes(client, connect: connect);
      addTearDown(nextPage.dispose);
      expect(nextPage.label(fast), isNotNull);
      expect(nextPage.best(client.profiles), isNull);
      client.profiles.remove(fast);
      client.notifyListeners();
      client.profiles.add(fast);
      client.notifyListeners();
      expect(probes.best(client.profiles), isNull);
      await probes.start([fast]);
      client
        ..state = 'running'
        ..notifyListeners();
      client
        ..state = 'disconnected'
        ..notifyListeners();
      expect(probes.best(client.profiles), isNull);
      await probes.start([fast]);
      final cancelled = probes.start(client.profiles);
      probes.cancel();
      await cancelled;
      expect(probes.best(client.profiles), isNull);
    },
  );
}
