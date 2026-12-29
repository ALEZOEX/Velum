import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/client.dart';

const _source = 'https://sub.invalid/first';
const _other = 'https://sub.invalid/second';
const _key = 'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443';
final _input = find.byKey(const ValueKey('arena-import-input'));
const _label = 'Полный список Xray';

const _automatic = 'Автоматически';
const _original = 'Только исходная ссылка';

void _expectMode(WidgetTester tester, String active) {
  for (final label in [_automatic, _original, _label]) {
    final chip = find.widgetWithText(ChoiceChip, label);
    expect(chip, findsOneWidget, reason: label);
    expect(tester.widget<ChoiceChip>(chip).selected, label == active);
    expect(tester.getSize(chip).height, greaterThanOrEqualTo(48));
  }
}

class _Client extends Fake implements VelumClient {
  _Client(this.androidVpn, {required this.sourceAware});
  final bool sourceAware;
  @override
  final bool androidVpn;
  @override
  bool get supportsSubscriptionRouting => androidVpn || sourceAware;
  @override
  final subscriptions = <Subscription>[];
  @override
  final profiles = <Profile>[];
  @override
  String get lastImportSummary => '';
  final imports = <(String, String?, bool?)>[];
  bool resetRequested = false;

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    resetRequested = resetSourceFormat;
    imports.add((text, userAgent, fullXray));
  }
}

Future<void> _tap(WidgetTester tester, String label) async {
  final button = find.text(label);
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<_Client> _preview(
  WidgetTester tester, {
  bool android = true,
  bool sourceAware = false,
}) async {
  final client = _Client(android, sourceAware: sourceAware);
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
  _expectMode(tester, _automatic);
  return client;
}

void main() {
  for (final android in [true, false]) {
    testWidgets(
      'Signed links default to an unchanged address (android=$android)',
      (tester) async {
        final client = await _preview(tester, android: android);
        const signed = '$_other?sig=example&until=123';
        await tester.enterText(_input, signed);
        await tester.pumpAndSettle();
        _expectMode(tester, _automatic);
        expect(find.textContaining('без изменения адреса'), findsOneWidget);
        await _tap(tester, _label);
        _expectMode(tester, _label);
        expect(find.textContaining('может нарушить подпись'), findsOneWidget);
        await _tap(tester, _automatic);
        _expectMode(tester, _automatic);
        expect(client.imports, isEmpty);
        await _tap(tester, 'Добавить провайдера');
        expect(client.imports, [(signed, null, null)]);
      },
    );
  }

  testWidgets('Import mode is readable on a narrow phone with large text', (
    tester,
  ) async {
    final client = await _preview(tester);
    await tester.binding.setSurfaceSize(const Size(320, 640));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    for (final label in [_original, _label, _automatic]) {
      await _tap(tester, label);
      _expectMode(tester, label);
      final text = tester.renderObject<RenderParagraph>(find.text(label));
      expect(text.didExceedMaxLines, isFalse);
      expect(tester.takeException(), isNull);
    }
    expect(client.imports, isEmpty);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, null, null)]);
  });

  testWidgets('desktop exposes discovery and an explicit compact opt-out', (
    tester,
  ) async {
    final client = await _preview(tester, android: false);
    expect(
      find.textContaining('По умолчанию ищем серверы и «Авто»'),
      findsOneWidget,
    );
    expect(find.textContaining('проверим расширенный'), findsOneWidget);
    expect(
      find.textContaining('DNS и маршруты останутся вашими'),
      findsOneWidget,
    );
    expect(find.textContaining('с вашего согласия'), findsNothing);
    await _tap(tester, _original);
    expect(find.text('Только исходная ссылка'), findsOneWidget);
    expect(client.imports, isEmpty);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, null, false)]);
  });

  testWidgets('capable desktop explains geodata and separate rules consent', (
    tester,
  ) async {
    final client = await _preview(tester, android: false, sourceAware: true);
    expect(
      find.textContaining('По умолчанию ищем серверы и «Авто»'),
      findsOneWidget,
    );
    expect(find.textContaining('загрузим недостающие геобазы'), findsOneWidget);
    expect(find.textContaining('с вашего согласия'), findsOneWidget);
    await _tap(tester, _label);
    expect(find.textContaining('format=xray'), findsOneWidget);
    expect(find.textContaining('с вашего согласия'), findsOneWidget);
    expect(client.imports, isEmpty);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, null, true)]);
  });

  testWidgets('reimport shows saved Xray and sends an explicit opt-out', (
    tester,
  ) async {
    final client = await _preview(tester);
    client.subscriptions.add(
      Subscription(
        id: 'sub-${stableId(_other)}',
        url: _other,
        title: 'Saved',
        fullXray: true,
      ),
    );
    await tester.enterText(_input, '  $_other  ');
    await tester.pumpAndSettle();
    _expectMode(tester, _label);
    await _tap(tester, _original);
    _expectMode(tester, _original);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports.single.$3, isFalse);
  });

  testWidgets(
    'primary action stays in view on a compact phone without scrolling',
    (tester) async {
      final client = await _preview(tester);
      final target = find.text('Добавить провайдера');
      expect(target.hitTestable(), findsOneWidget);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(client.imports, [(_source, null, null)]);
    },
  );

  testWidgets('full Xray is opt-in and works with a custom agent', (
    tester,
  ) async {
    final client = await _preview(tester);
    expect(
      tester.getSize(find.widgetWithText(ChoiceChip, _label)).height,
      greaterThanOrEqualTo(48),
    );
    await _tap(tester, _label);
    await _tap(tester, 'Указать User-Agent');
    await tester.enterText(
      find.byKey(const ValueKey('arena-import-user-agent')),
      'Test/1',
    );
    expect(client.imports, isEmpty);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_source, 'Test/1', true)]);
  });

  testWidgets('replacement preserves the existing subscription format', (
    tester,
  ) async {
    final client = await _preview(tester);
    await _tap(tester, _label);
    await tester.enterText(_input, _other);
    await tester.pumpAndSettle();
    _expectMode(tester, _automatic);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_other, null, null)]);
  });

  testWidgets('a saved opt-out can be reset only by the explicit button', (
    tester,
  ) async {
    final client = await _preview(tester);
    client.subscriptions.add(
      Subscription(
        id: 'sub-${stableId(_other)}',
        url: _other,
        title: 'Saved',
        originalOnly: true,
      ),
    );
    await tester.enterText(_input, _other);
    await tester.pumpAndSettle();
    _expectMode(tester, _original);
    await _tap(tester, _automatic);
    _expectMode(tester, _automatic);
    await _tap(tester, 'Добавить провайдера');
    expect(client.imports, [(_other, null, null)]);
    expect(client.resetRequested, isTrue);
  });

  testWidgets('local keys have no Xray option', (tester) async {
    await _preview(tester);
    await _tap(tester, _label);
    await tester.enterText(_input, _key);
    await tester.pumpAndSettle();
    expect(find.text(_label), findsNothing);
  });
}
