import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_home_servers.dart';
import 'package:velum/mobile_source_commands.dart';

class _CountedSource extends Subscription {
  _CountedSource() : super(id: 'b', url: 'https://b.invalid', title: 'Second');

  int reads = 0;

  @override
  String get title {
    reads++;
    return super.title;
  }
}

void main() {
  testWidgets(
    'status frames reuse source labels until a subscription changes',
    (tester) async {
      final client = VelumClient.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected service request'),
      );
      addTearDown(client.dispose);
      Profile server(String name, String id) => parseProfile(
        'vless://11111111-1111-4111-8111-111111111111@$name.invalid:443#$name',
        subscriptionId: id,
      );
      final second = _CountedSource();
      client.subscriptions.addAll([
        const Subscription(id: 'a', url: 'https://a.invalid', title: 'First'),
        second,
      ]);
      client.profiles.addAll([
        for (var i = 0; i < 500; i++) server('host$i', i < 250 ? 'a' : 'b'),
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
      expect(second.reads, greaterThan(0));
      final initialReads = second.reads;
      for (var frame = 0; frame < 5; frame++) {
        await render();
      }
      expect(second.reads, initialReads);
      expect(find.text('First'), findsOneWidget);

      client.subscriptions[1] = const Subscription(
        id: 'b',
        url: 'https://b.invalid',
        title: 'FIRST',
      );
      await render();
      expect(find.text('№1 First'), findsOneWidget);
    },
  );
}
