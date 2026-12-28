import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => throw StateError('Unexpected platform call'),
      ) {
    state = 'disconnected';
  }

  final imports = <String>[];

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports.add(text);
  }
}

void main() {
  testWidgets('empty Servers reads only on tap and discards cancelled paste', (
    t,
  ) async {
    final client = _Client();
    addTearDown(client.dispose);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final messenger = t.binding.defaultBinaryMessenger;
    final calls = <String>[];
    var source = 'https://sub.invalid/private-first';
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      // EditableText checks paste availability without reading clipboard data.
      if (call.method == 'Clipboard.hasStrings') return {'value': true};
      if (call.method.startsWith('Clipboard.')) calls.add(call.method);
      if (call.method == 'Clipboard.getData') return {'text': source};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    Future<void> tap(Finder target) async {
      await t.ensureVisible(target);
      await t.tap(target);
      await t.pumpAndSettle();
    }

    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
    await tap(find.byType(NavigationDestination).at(1));
    expect(find.byType(MobileServers), findsOneWidget);
    expect(calls, isEmpty);
    final paste = find.text('Вставить ссылку');
    await tap(paste);
    expect(calls, ['Clipboard.getData']);
    expect(find.text('HTTPS-подписка'), findsOneWidget);
    expect(find.textContaining('private-', findRichText: true), findsNothing);
    expect(client.imports, isEmpty);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(client.imports, isEmpty);
    expect(client.subscriptions, isEmpty);
    expect(client.profiles, isEmpty);
    expect(calls, ['Clipboard.getData']);

    source = 'https://sub.invalid/private-second';
    await tap(paste);
    expect(find.textContaining('private-', findRichText: true), findsNothing);
    expect(client.imports, isEmpty);
    await tap(find.text('Добавить провайдера'));
    expect(client.imports, [source]);
    expect(calls, ['Clipboard.getData', 'Clipboard.getData']);
  });
}
