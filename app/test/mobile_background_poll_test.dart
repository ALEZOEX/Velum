import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

// Keep initialization in the widget test's fake clock and off the filesystem.
class _NoStorage extends Fake implements Directory {
  @override
  Future<Directory> create({bool recursive = false}) async =>
      throw const FileSystemException('No test storage');
}

class _Client extends VelumClient {
  _Client(List<String> calls, {Map<String, dynamic> Function()? status})
    : super.android(
        directory: _NoStorage(),
        request: (method, body) async {
          calls.add(method);
          return status?.call() ?? {'state': 'running'};
        },
      );

  int checks = 0;

  @override
  Future<void> checkSubscriptionUpdates({DateTime? now}) async {
    checks++;
  }
}

void main() {
  testWidgets(
    'status ticks update the page without recreating the app or navigation',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final calls = <String>[];
      var running = true;
      final client = _Client(
        calls,
        status: () => {
          'state': running ? 'running' : 'disconnected',
          'uptimeSeconds': (calls.length - 1) * 3,
        },
      );
      await client.initialize();
      await tester.pumpWidget(MobileApp(client: client));
      final app = find.byType(MaterialApp);
      final navigation = find.byType(NavigationBar);
      final backdrop = find.byType(ArenaBackdrop);
      final original = tester.widget<MaterialApp>(app);
      final apps = Set<Widget>.identity()..add(original);
      final bars = Set<Widget>.identity()..add(tester.widget(navigation));
      for (var tick = 1; tick <= 10; tick++) {
        await tester.pump(const Duration(seconds: 3));
        await tester.pump();
        expect(
          find.text('00:00:${(tick * 3).toString().padLeft(2, '0')}'),
          findsOneWidget,
        );
        apps.add(tester.widget(app));
        bars.add(tester.widget(navigation));
      }
      expect(calls, List.filled(11, 'status'));
      expect((apps.length, bars.length), (1, 1));
      expect(tester.widget<ArenaBackdrop>(backdrop).connected, isTrue);

      running = false;
      client.settings['patternIntensity'] = 35;
      await client.refresh();
      await tester.pumpAndSettle();
      expect(tester.widget<ArenaBackdrop>(backdrop).connected, isFalse);
      expect(tester.widget<ArenaBackdrop>(backdrop).intensity, 35);
      expect(tester.widget(app), same(original));

      client.settings['themeId'] = 'cyber-orchid';
      await client.refresh();
      await tester.pumpAndSettle();
      expect(
        tester.widget<MaterialApp>(app).darkTheme!.colorScheme.primary,
        const Color(0xff80ff72),
      );
      await tester.pumpWidget(const SizedBox());
      client.dispose();
    },
  );

  testWidgets('only periodic Android status pauses while hidden', (
    tester,
  ) async {
    final change = tester.binding.handleAppLifecycleStateChanged;
    change(AppLifecycleState.resumed);
    final calls = <String>[];
    final client = _Client(calls);
    await client.initialize();
    await tester.pumpWidget(MobileApp(client: client));
    expect(calls, ['status']);
    for (var cycle = 1; cycle <= 2; cycle++) {
      calls.clear();
      change(AppLifecycleState.inactive);
      change(AppLifecycleState.hidden);
      await tester.pump(const Duration(seconds: 3));
      change(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 57));
      expect(calls, isEmpty);
      expect(client.checks, cycle);
      expect(client.running, isTrue);
      await client.refresh();
      expect(calls, ['status']);
      change(AppLifecycleState.hidden);
      change(AppLifecycleState.inactive);
      change(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls, ['status', 'status']);
      await tester.pump(const Duration(seconds: 3));
      expect(calls, ['status', 'status', 'status']);
    }
    await tester.pumpWidget(const SizedBox());
    client.dispose();
  });

  for (final initialState in ['disconnected', 'running']) {
    testWidgets(
      'resume from $initialState does not repeat startup auto-connect',
      (tester) async {
        final change = tester.binding.handleAppLifecycleStateChanged;
        change(AppLifecycleState.resumed);
        final calls = <String>[];
        var state = initialState;
        final client = _Client(calls, status: () => {'state': state});
        await client.initialize();
        client.profiles.add(parseProfile('socks5://node.invalid:1080#Node'));
        client.settings['autoConnect'] = true;
        await tester.pumpWidget(MobileApp(client: client));
        calls.clear();

        change(AppLifecycleState.inactive);
        change(AppLifecycleState.hidden);
        change(AppLifecycleState.paused);
        state = 'disconnected';
        change(AppLifecycleState.hidden);
        change(AppLifecycleState.inactive);
        change(AppLifecycleState.resumed);
        await tester.pump();
        await tester.pump();

        expect(calls, ['status']);
        expect(find.text('VPN выключен'), findsOneWidget);
        expect(client.settings['autoConnect'], isTrue);
        await tester.pumpWidget(const SizedBox());
        client.dispose();
      },
    );
  }

  testWidgets('replacement client alone receives lifecycle changes', (
    tester,
  ) async {
    final change = tester.binding.handleAppLifecycleStateChanged;
    change(AppLifecycleState.resumed);
    final firstCalls = <String>[];
    final secondCalls = <String>[];
    final first = _Client(firstCalls);
    final second = _Client(secondCalls);
    await first.initialize();
    await second.initialize();
    await tester.pumpWidget(MobileApp(client: first));
    await tester.pumpWidget(MobileApp(client: second));
    change(AppLifecycleState.inactive);
    change(AppLifecycleState.hidden);
    await tester.pump(const Duration(seconds: 3));
    expect(firstCalls, ['status', 'status']);
    expect(secondCalls, ['status']);
    change(AppLifecycleState.inactive);
    change(AppLifecycleState.resumed);
    await tester.pump();
    expect(firstCalls, ['status', 'status']);
    expect(secondCalls, ['status', 'status']);
    await tester.pumpWidget(const SizedBox());
    first.dispose();
    second.dispose();
  });
}
