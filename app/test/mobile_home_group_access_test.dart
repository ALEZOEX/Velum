import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_home_servers.dart';
import 'package:velum/mobile_source_commands.dart';

void main() {
  testWidgets('a repopulated current source opens after losing its toggle', (
    tester,
  ) async {
    final client = VelumClient.android(
      directory: Directory('unused'),
      request: (_, _) => fail('Unexpected service request'),
    );
    addTearDown(client.dispose);
    Profile server(String name, String id) => parseProfile(
      'vless://11111111-1111-4111-8111-111111111111@$name.invalid:443#$name',
      subscriptionId: id,
    );
    client.profiles.addAll([
      server('Selected', 'a'),
      server('First', 'a'),
      server('Other', 'b'),
    ]);

    Future<void> render() => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              MobileHomeServers(
                client: client,
                selectedTile: const Text('Selected'),
                toolbar: const SizedBox.shrink(),
                commands: const MobileSourceCommands(),
                footer: const SizedBox.shrink(),
                onChoose: (_) {},
                onSource: (_) {},
                onManage: (_) {},
              ),
            ],
          ),
        ),
      ),
    );

    await render();
    expect(find.text('First'), findsOneWidget);
    await tester.tap(find.text('Свернуть все'));
    await tester.pumpAndSettle();
    expect(find.text('First'), findsNothing);

    client.profiles.removeAt(1);
    await render();
    expect(find.byIcon(Icons.expand_more), findsOneWidget);
    client.profiles.add(server('Replacement', 'a'));
    await render();
    expect(find.text('Replacement'), findsOneWidget);
    expect(find.text('Other'), findsNothing);
  });
}
