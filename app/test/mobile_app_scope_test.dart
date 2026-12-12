import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_app_scope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/apps');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const rows = [
    {'label': 'Launcher', 'name': 'org.test.game', 'id': '12003:first'},
    {'label': 'Launcher', 'name': 'org.test.other', 'id': '12004:second'},
  ];
  late List<Object?> writes;
  String mode = 'all';
  Object? failure;
  Completer<void>? barrier;
  setUp(() {
    mode = 'all';
    failure = null;
    barrier = null;
    writes = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'list') {
        return {'mode': mode, 'apps': rows, 'selected': ifSelected(mode)};
      }
      expect(call.method, 'save');
      writes.add(call.arguments);
      if (failure != null) throw failure!;
      await barrier?.future;
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> start(WidgetTester tester) async {
    tester.view.physicalSize = const Size(350, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(builder: (_) => const MobileAppScope()),
              ),
              child: const Text('Настройки'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Only routes chosen package even with identical labels, double submit is ignored',
    (t) async {
      await start(t);
      await t.tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      await t.tap(find.text('Только выбранные').last);
      await t.pumpAndSettle();
      expect(
        t.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await t.enterText(find.byType(TextField), 'GAME');
      await t.pumpAndSettle();
      expect(find.text('org.test.other'), findsNothing);
      final target = find.text('org.test.game');
      await t.ensureVisible(target);
      await t.tap(target);
      await t.pumpAndSettle();
      barrier = Completer<void>();
      await t.tap(find.text('Сохранить'));
      await t.tap(find.text('Сохранить'));
      await t.pump();
      expect(writes, [
        {
          'mode': 'only',
          'identities': {'org.test.game': '12003:first'},
        },
      ]);
      barrier!.complete();
      await t.pumpAndSettle();
      expect(find.text('Настройки'), findsOneWidget);
    },
  );

  testWidgets('Missing package cannot silently reset to all', (t) async {
    mode = 'invalid';
    await start(t);
    expect(find.textContaining('изменилось или удалено'), findsOneWidget);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(writes, isEmpty);
  });

  testWidgets('Reset sends an empty selection and no package metadata', (
    t,
  ) async {
    mode = 'except';
    await start(t);
    await t.tap(find.byType(DropdownButtonFormField<String>));
    await t.pumpAndSettle();
    await t.tap(find.text('Все приложения').last);
    await t.pumpAndSettle();
    await t.tap(find.text('Сохранить'));
    await t.pumpAndSettle();
    expect(writes, [
      {'mode': 'all', 'identities': {}},
    ]);
  });

  testWidgets(
    'Native refusal keeps selection and does not expose platform details',
    (t) async {
      mode = 'except';
      failure = PlatformException(code: 'active', message: 'sensitive');
      await start(t);
      await t.tap(find.text('Сохранить'));
      await t.pumpAndSettle();
      expect(writes, [
        {
          'mode': 'except',
          'identities': {'org.test.other': '12004:second'},
        },
      ]);
      expect(find.textContaining('Сначала отключите VPN'), findsOneWidget);
      expect(find.textContaining('sensitive'), findsNothing);
      expect(find.byType(MobileAppScope), findsOneWidget);
    },
  );
}

List<String> ifSelected(String mode) =>
    mode == 'except' ? ['org.test.other'] : [];
