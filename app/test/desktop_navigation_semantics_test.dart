import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';

class _Client extends VelumClient {
  final selections = <int>[];

  @override
  Future<void> select(int index) async {
    selections.add(index);
    selected = index;
    notifyListeners();
  }

  @override
  Future<void> toggle() => throw StateError('Unexpected connection attempt');
}

void main() {
  for (final size in [const Size(480, 900), const Size(1280, 720)]) {
    testWidgets('Desktop exposes navigation and selection at $size', (
      tester,
    ) async {
      final client = _Client()
        ..profiles.addAll(const [
          Profile('socks5://127.0.0.1:41001', 'VelumFixtureA', id: 'a'),
          Profile('socks5://127.0.0.1:41002', 'VelumFixtureB', id: 'b'),
        ]);
      addTearDown(client.dispose);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(VelumApp(client: client, initialize: false));
      await tester.pumpAndSettle();

      void check(Pattern name, {bool? selected}) {
        final match = find.semantics.byLabel(name);
        expect(match, findsOne);
        expect(
          match.evaluate().single,
          isSemantics(
            isButton: true,
            isSelected: selected,
            isEnabled: selected != true,
            hasTapAction: selected != true,
          ),
        );
      }

      Future<void> invoke(Pattern name) async {
        tester.semantics.tap(find.semantics.byLabel(name));
        await tester.pumpAndSettle();
      }

      check('Подключить');
      check('Настройки');
      check('Серверы');
      await invoke('Серверы');
      final first = RegExp(r'\bVelumFixtureA\b');
      final second = RegExp(r'\bVelumFixtureB\b');
      check(first, selected: true);
      check(second, selected: false);
      await invoke(second);
      check(first, selected: false);
      check(second, selected: true);
      expect(client.selections, [1]);
      await invoke('Подключение');
      check('Подключить');
    });
  }
}
