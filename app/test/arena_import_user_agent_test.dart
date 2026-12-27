import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';

const _source = 'https://sub.invalid/first';
const _other = 'https://sub.invalid/second';
const _key = 'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443';
final _input = find.byKey(const ValueKey('arena-import-input'));
final _field = find.byKey(const ValueKey('arena-import-user-agent'));

class _Client extends Fake implements VelumClient {
  @override
  final subscriptions = <Subscription>[];
  @override
  bool get androidVpn => true;
  @override
  bool get supportsSubscriptionRouting => true;
  @override
  final profiles = <Profile>[];
  @override
  String get lastImportSummary => '';
  final imports = <(String, String?)>[];

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports.add((text, userAgent));
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<_Client> _preview(WidgetTester tester) async {
  final client = _Client();
  await tester.binding.setSurfaceSize(const Size(360, 640));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showArenaImport(context, client),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, 'Open');
  await tester.enterText(_input, _source);
  await tester.pumpAndSettle();
  expect(_field, findsNothing);
  expect(find.text('Указать User-Agent'), findsOneWidget);
  return client;
}

void main() {
  testWidgets('HTTPS sends an explicit User-Agent only on confirmation', (
    tester,
  ) async {
    final client = await _preview(tester);
    final button = find.widgetWithText(TextButton, 'Указать User-Agent');
    expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
    await _tap(tester, 'Указать User-Agent');
    expect(tester.getSize(_field).height, greaterThanOrEqualTo(48));
    await tester.enterText(_field, ' TestAgent/1 ');
    await tester.pumpAndSettle();
    expect(client.imports, isEmpty);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, 'TestAgent/1')]);
  });

  testWidgets('rejects links as User-Agent and accepts a blank field', (
    tester,
  ) async {
    final client = await _preview(tester);
    await _tap(tester, 'Указать User-Agent');
    await tester.enterText(_field, _other);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, isEmpty);
    expect(_field, findsOneWidget);
    await tester.enterText(_field, '   ');
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, null)]);
  });

  testWidgets('reset discards a previously entered User-Agent', (tester) async {
    final client = await _preview(tester);
    await _tap(tester, 'Указать User-Agent');
    await tester.enterText(_field, 'TestAgent/1');
    await _tap(tester, 'Сбросить User-Agent');
    expect(_field, findsNothing);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, null)]);
  });

  for (final replacement in [_other, _key]) {
    testWidgets(
      'User-Agent is discarded on change to ${Uri.parse(replacement).scheme}',
      (tester) async {
        final client = await _preview(tester);
        await _tap(tester, 'Указать User-Agent');
        await tester.enterText(_field, 'TestAgent/1');
        await tester.enterText(_input, replacement);
        await tester.pumpAndSettle();
        expect(_field, findsNothing);
        final remote = replacement == _other;
        expect(
          find.text('Указать User-Agent'),
          remote ? findsOneWidget : findsNothing,
        );
        expect(client.imports, isEmpty);
        await _tap(tester, remote ? 'Добавить провайдера' : 'Добавить сервер');
        expect(client.imports, [(replacement, null)]);
      },
    );
  }
}
