import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_private_screen.dart';

void main() {
  testWidgets('a late Android reply cannot reveal a dismissed dialog', (
    tester,
  ) async {
    const channel = MethodChannel('velum/private_screen');
    final messenger = tester.binding.defaultBinaryMessenger;
    final gate = Completer<bool>();
    final calls = <bool>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final enabled = call.arguments as bool;
      calls.add(enabled);
      return enabled ? gate.future : true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    var builds = 0;
    final result = showDialog<void>(
      context: context,
      builder: (_) => mobilePrivateScreen(
        Builder(
          builder: (_) {
            builds++;
            return const AlertDialog(content: Text('synthetic'));
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, [true]);
    await tester.binding.handlePopRoute();
    await tester.pump();
    gate.complete(true);
    await tester.pump(const Duration(milliseconds: 16));
    expect(calls, [true]);
    await tester.pumpAndSettle();
    await result;
    expect(builds, 0);
    expect(calls, [true, false]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
