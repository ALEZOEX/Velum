import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_parse.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

void main() {
  testWidgets('copy feedback stays visible below a single Xray feed preview', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 480);
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final group = {
      'outbounds': [
        for (final tag in ['Private-A', 'Private-B'])
          {
            'tag': tag,
            'protocol': 'vless',
            'settings': {
              'address': '192.0.2.1',
              'port': 443,
              'id': '00000000-0000-4000-8000-000000000001',
            },
            'streamSettings': {
              'network': 'tcp',
              'security': 'tls',
              'tlsSettings': {'serverName': 'private.invalid'},
            },
          },
        {'tag': 'direct', 'protocol': 'freedom'},
      ],
    };
    final preview = (await tester.runAsync(
      () => parseFetchedSubscription(
        jsonEncode(List.filled(94, group)),
        'source',
        preview: true,
      ),
    ))!;
    final counts = preview.counts!;
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      },
    );
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final dialog = showSubscriptionReview(
      tester.element(find.byType(Scaffold)),
      customAgent: false,
      fetch: (_, _) async => SubscriptionReview(
        current: 188,
        received: preview.parsed.received,
        imported: preview.parsed.profiles.length,
        withSni: counts.withSni,
        tcp: counts.tcp,
        xhttp: counts.xhttp,
        format: preview.parsed.format,
        userAgentChanged: false,
        onApply: () async => fail('Unexpected save'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Проверить'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Проверить'));
    await tester.pumpAndSettle();
    const totals = 'Получено — 188\nК импорту — 2 · Дубликаты — 186';
    expect(find.textContaining(totals), findsOneWidget);
    final copy = find.byType(ElevatedButton);
    await Scrollable.ensureVisible(tester.element(copy), alignment: 1);
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(copied, contains(totals));
    expect(copied, contains('С SNI — 2\nTCP — 2 · XHTTP — 0'));
    expect(copied, isNot(contains('private.invalid')));
    expect(copied, isNot(contains('Private-')));
    final feedback = find.text('Сводка скопирована');
    expect(feedback.hitTestable(at: const Alignment(0, 0.9)), findsOneWidget);
    expect(copy.hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text('Отмена'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(await dialog, isFalse);
  });
}
