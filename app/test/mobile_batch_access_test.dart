import 'dart:async';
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
        request: (_, _) => throw StateError('Unexpected platform call'),
      ) {
    state = 'disconnected';
  }

  @override
  Future<void> activateProfile(int index) async {
    selected = index;
    notifyListeners();
  }
}

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

void main() {
  testWidgets(
    '188 TCP targets remain usable with large Android text and navigation',
    (tester) async {
      final client = _Client();
      addTearDown(client.dispose);
      client.profiles.addAll(
        List.generate(
          188,
          (i) => parseProfile(
            'trojan://fake@node$i.invalid:443?sni=front$i.invalid#Node${i.toString().padLeft(3, '0')}',
          ),
        ),
      );
      final gate = Completer<void>();
      final hosts = <String>{};
      var selections = 0;
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        MaterialApp(
          theme: arenaTheme(Brightness.dark),
          home: Scaffold(
            bottomNavigationBar: NavigationBar(
              destinations: const [
                NavigationDestination(icon: Icon(Icons.home), label: 'VPN'),
                NavigationDestination(icon: Icon(Icons.list), label: 'Серверы'),
              ],
            ),
            body: MobileServers(
              client: client,
              onSelected: () => selections++,
              onImport: () => fail('Unexpected import'),
              connect: (host, port) async {
                hosts.add(host);
                if (hosts.length > 184) await gate.future;
                return ConnectionTask.fromSocket(
                  Future<Socket>.value(_Socket()),
                  () {},
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('Пинг TCP'));
      await tester.pumpAndSettle();
      expect(find.text('Стоп · 184/188').hitTestable(), findsOneWidget);
      gate.complete();
      await tester.pumpAndSettle();
      expect(hosts, hasLength(188));
      await tester.enterText(find.byType(TextField), 'FRONT187.INVALID');
      await tester.pumpAndSettle();
      expect(find.textContaining('Профилей 1 из 188'), findsOneWidget);
      final last = find.descendant(
        of: find.byType(ListTile),
        matching: find.text('Node187'),
      );
      await tester.scrollUntilVisible(
        last.hitTestable(),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(client.selected, 187);
      expect(selections, 1);
    },
  );
}
