import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_servers.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      ) {
    state = 'running';
    profiles.add(
      parseProfile(
        'vless://synthetic-user@edge.invalid:443?security=reality'
        '&type=xhttp&sni=front.invalid&path=%2Fprivate&host=http.invalid'
        '&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=bb11#North',
        subscriptionId: 'fixture',
      ),
    );
  }

  int imports = 0;
  bool failImport = false;

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports++;
    if (failImport) throw FormatException(text);
    profiles.add(parseSubscription(text).profiles.single);
    notifyListeners();
  }
}

void main() {
  late _Client client;

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.ensureVisible(finder);
    await t.pumpAndSettle();
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  Future<void> open(WidgetTester t) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    client = _Client();
    addTearDown(client.dispose);
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: client,
            builder: (_, _) => MobileServers(
              client: client,
              onSelected: () => fail('Unexpected selection'),
              onImport: () => fail('Unexpected import dialog'),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await tap(t, find.byTooltip('Действия с сервером'));
    await tap(t, find.text('Создать личную копию'));
  }

  void checkPrivacy() {
    for (final token in [
      'synthetic-user',
      'AAAAAAA',
      'bb11',
      'private',
      'http.invalid',
    ]) {
      expect(find.textContaining(token, findRichText: true), findsNothing);
    }
  }

  testWidgets('menu edits a local copy without changing the active server', (
    t,
  ) async {
    await open(t);
    final source = client.profiles.single;
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(3));
    expect(find.text('front.invalid'), findsOneWidget);
    checkPrivacy();
    await t.enterText(fields.at(0), '192.0.2.2');
    await t.enterText(fields.at(1), '65536');
    await tap(t, find.text('Сохранить копию'));
    expect(find.textContaining('от 1 до 65535'), findsOneWidget);
    expect(client.imports, 0);
    await t.enterText(fields.at(1), '8443');
    await t.enterText(fields.at(2), 'new.invalid');
    await tap(t, find.text('Сохранить копию'));
    expect(client.imports, 1);
    expect(client.profiles[client.selected], same(source));
    final copy = client.profiles.last;
    expect(copy.server, '192.0.2.2');
    expect(copy.port, 8443);
    expect(copy.sni, 'new.invalid');
    expect(copy.subscriptionId, isNull);
    expect(find.text('Личная копия сохранена.'), findsOneWidget);
    checkPrivacy();
  });

  testWidgets('refresh during edit invalidates the source', (t) async {
    await open(t);
    client.profiles[0] = client.profiles.single.copyWith(
      uri: client.profiles.single.uri.replaceFirst(
        'edge.invalid',
        'different.invalid',
      ),
    );
    await tap(t, find.text('Сохранить копию'));
    expect(client.imports, 0);
    expect(find.textContaining('Сервер изменился'), findsOneWidget);
  });

  testWidgets('duplicate and cancelled changes do not import', (t) async {
    await open(t);
    client.profiles.add(parseProfile(client.profiles.first.uri));
    await tap(t, find.text('Сохранить копию'));
    expect(find.textContaining('уже есть'), findsOneWidget);
    await tap(t, find.text('Отмена'));
    expect(client.imports, 0);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('import error never displays the server link', (t) async {
    await open(t);
    client.failImport = true;
    await tap(t, find.text('Сохранить копию'));
    expect(find.text('Не удалось сохранить копию сервера.'), findsOneWidget);
    checkPrivacy();
  });
}
