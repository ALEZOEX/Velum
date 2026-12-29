import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';

const _label = 'Сообщение провайдера';
const _notice = 'Плановые работы в субботу';
const _source = Subscription(
  id: 'north',
  title: 'Север',
  url: 'https://north.invalid',
  announceText: _notice,
);

Future<VelumClient> _show(WidgetTester tester, Subscription source) async {
  final client = VelumClient.android(
    directory: Directory('unused'),
    request: (_, _) => fail('Unexpected platform call'),
  );
  addTearDown(client.dispose);
  client.subscriptions.add(source);
  await _render(tester, client);
  return client;
}

Future<void> _render(WidgetTester tester, VelumClient client) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: const TextScaler.linear(2)),
        child: child!,
      ),
      home: Scaffold(
        body: MobileSubscriptions(
          client: client,
          onImport: () => fail('Unexpected import'),
          onSelected: () => fail('Unexpected selection'),
        ),
      ),
    ),
  );
}

Future<void> _toggle(WidgetTester tester) async {
  final button = find.widgetWithText(TextButton, _label);
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
  await tester.tap(button.hitTestable());
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('message requires a tap and can be hidden at 320dp and 2x', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await _show(tester, _source);
    expect(find.text(_notice, skipOffstage: false), findsNothing);
    expect(find.bySemanticsLabel(_notice), findsNothing);
    await _toggle(tester);
    final message = find.text(_notice);
    expect(message, findsOneWidget);
    expect(tester.widget<Text>(message).data, _notice);
    await tester.ensureVisible(message);
    await tester.pumpAndSettle();
    await tester.tap(message.hitTestable());
    await tester.pumpAndSettle();
    expect(find.text(_label), findsOneWidget);
    await _toggle(tester);
    expect(find.text(_notice, skipOffstage: false), findsNothing);
  });

  testWidgets('replacement and refresh each require a new tap', (tester) async {
    final client = await _show(tester, _source);
    await _toggle(tester);
    expect(find.text(_notice), findsOneWidget);
    const other = Subscription(
      id: 'south',
      title: 'Юг',
      url: 'https://other.invalid',
      announceText: _notice,
    );
    client.subscriptions[0] = other;
    await _render(tester, client);
    expect(find.text(_notice), findsNothing);
    await _toggle(tester);
    expect(find.text(_notice), findsOneWidget);

    const latest = 'Работы завершены';
    final raw = 'base64:${base64.encode(utf8.encode(latest))}';
    client.subscriptions[0] = other.copyWith(announceText: raw);
    await _render(tester, client);
    expect(find.text(_notice), findsNothing);
    expect(find.text(latest), findsNothing);
    await _toggle(tester);
    expect(find.text(latest), findsOneWidget);
    expect(find.text(raw, skipOffstage: false), findsNothing);
  });

  testWidgets('empty announcements omit the control', (tester) async {
    await _show(tester, _source.copyWith(announceText: '   '));
    expect(find.text('Север'), findsWidgets);
    expect(find.text(_label), findsNothing);
  });
}
