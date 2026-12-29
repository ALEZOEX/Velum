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

  testWidgets(
    'Resetting a 194-server list keeps provider controls in their own accessible groups',
    (tester) async {
      final client = _Client();
      addTearDown(client.dispose);
      for (final (index, count) in [50, 48, 48, 48].indexed) {
        final owner = 'provider-${index + 1}';
        client.subscriptions.add(
          Subscription(
            id: owner,
            title: 'VelumProvider${index + 1}',
            url: 'https://example.invalid/$owner',
            autoUpdate: false,
          ),
        );
        for (var j = 0; j < count; j++) {
          final n = client.profiles.length;
          client.profiles.add(
            Profile(
              'socks5://127.0.0.1:${41001 + n}',
              'Fixture$n',
              id: 'fixture-$n',
              subscriptionId: owner,
              favorite: n == 50,
            ),
          );
        }
      }
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(VelumApp(client: client, initialize: false));
      await tester.pumpAndSettle();

      Future<void> tap(Pattern label) async {
        tester.semantics.tap(find.semantics.byLabel(label));
        await tester.pumpAndSettle();
      }

      final firstGroup = RegExp(r'\bVelumProvider1\b');
      final secondGroup = RegExp(r'\bVelumProvider2\b');
      final firstRow = RegExp(r'\bFixture1\b');
      final favorite = RegExp(r'\bFixture50\b');
      await tap('Серверы');
      await tap(firstRow);
      await tap('Избранное');
      await tap(favorite);
      expect(find.semantics.byLabel(firstGroup), findsNothing);
      await tap('Сбросить фильтры');
      expect(find.semantics.byLabel(firstRow), findsOne);
      expect(find.semantics.byLabel(favorite), findsNothing);
      await tap(firstGroup);
      final selected = find.semantics.byLabel(favorite).evaluate().single;
      expect(selected, isSemantics(isSelected: true, isButton: true));
      expect(client.selections, [1, 50]);
      final first = find.semantics.byLabel(firstGroup).evaluate().single;
      final second = find.semantics.byLabel(secondGroup).evaluate().single;
      expect(second.parent, isNotNull);
      expect(selected.parent, same(second.parent));
      expect(first.parent, isNot(same(second.parent)));
      await tap('Подключение');
      expect(find.semantics.byLabel('Подключить'), findsOne);
    },
  );
}
