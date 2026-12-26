import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

// Keep initialization in the widget test's fake clock and off the filesystem.
class _NoStorage extends Fake implements Directory {
  @override
  Future<Directory> create({bool recursive = false}) async =>
      throw const FileSystemException('No test storage');
}

class _Client extends VelumClient {
  _Client(List<String> calls)
    : super.android(
        directory: _NoStorage(),
        request: (method, body) async {
          calls.add(method);
          return {'state': 'running'};
        },
      );

  int checks = 0;

  @override
  Future<void> checkSubscriptionUpdates({DateTime? now}) async {
    checks++;
  }
}

void main() {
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
