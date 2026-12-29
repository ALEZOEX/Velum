import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_import.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_servers.dart';
import 'package:velum/subscription_review.dart';
import 'package:velum/subscription_review_dialog.dart';

const _url = 'https://provider.invalid/private-token';
const _reason =
    'Список Xray не принят. Не все исходные серверы удалось сопоставить.';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected platform call'),
      );

  final checks = <bool?>[];
  bool failImport = false;
  Completer<void>? pending;
  String reason = _reason;

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    if (pending != null) await pending!.future;
    if (failImport) {
      throw const FormatException('Подписка вернула HTTP 403. $_url');
    }
    lastImportSummary = 'Импортировано 4 из 4. Пропущено дублей 0.';
    subscriptions.add(
      Subscription(
        id: 'sub-${stableId(text)}',
        title: 'Test',
        url: text,
        importSummary: lastImportSummary,
        importFormat: SubscriptionFormat.encodedLinks,
      ),
    );
  }

  @override
  String? discoveryMessage(Subscription source) => reason;

  @override
  Future<SubscriptionReview> previewSubscription(
    Subscription source, {
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    checks.add(fullXray);
    throw const FormatException('Подписка вернула HTTP 403. $_url');
  }
}

void main() {
  late _Client client;

  Future<void> tap(WidgetTester tester, String label) async {
    final button = find.text(label);
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  Future<void> paste(
    WidgetTester tester, {
    bool fail = false,
    bool typed = false,
    ThemeData? theme,
    Completer<void>? pending,
  }) async {
    client = _Client()
      ..failImport = fail
      ..pending = pending;
    addTearDown(client.dispose);
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(theme: theme, home: const Scaffold()));
    showArenaImport(tester.element(find.byType(Scaffold)), client);
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('arena-import-input'));
    if (typed) {
      await tester.showKeyboard(field);
      for (var i = 1; i <= _url.length; i++) {
        tester.testTextInput.enterText(_url.substring(0, i));
      }
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.widget<TextField>(field).controller!.text, _url);
    } else {
      await tester.enterText(field, _url);
    }
    await tester.pumpAndSettle();
    await tap(tester, 'Добавить провайдера');
  }

  testWidgets(
    'compact source keeps a manual comparison after the notice expires',
    (tester) async {
      client = _Client()..state = 'disconnected';
      addTearDown(client.dispose);
      await client.importText(_url);
      final sub = client.subscriptions.single.copyWith(
        lastUpdated: DateTime.utc(2026, 12, 1),
      );
      client.subscriptions[0] = sub;
      await tester.binding.setSurfaceSize(const Size(320, 568));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: client,
              builder: (_, _) => MobileSubscriptions(
                client: client,
                onImport: () => fail('Unexpected import'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 15));
      const compare = 'Сравнить с полным списком Xray';
      expect(find.text(_reason), findsOneWidget);
      expect(find.textContaining('private-token'), findsNothing);
      const details = 'Как считается число серверов';
      await tap(tester, details);
      expect(find.textContaining('Нажмите «$compare»'), findsOneWidget);
      expect(
        find.textContaining('Нажмите «Проверить ответ подписки»'),
        findsNothing,
      );
      await tap(tester, details);
      await tap(tester, compare);
      expect(
        tester
            .widget<ChoiceChip>(
              find.widgetWithText(ChoiceChip, 'Полный список Xray'),
            )
            .selected,
        isTrue,
      );
      expect(client.checks, isEmpty);
      expect(client.subscriptions.single.fullXray, isFalse);
      await tap(tester, 'Проверить');
      expect(client.checks, [true]);
      expect(find.textContaining('HTTP 403'), findsOneWidget);
      expect(find.textContaining('private-token'), findsNothing);
      await tap(tester, 'Отмена');
      for (final next in [
        sub.copyWith(fullXray: true),
        sub.copyWith(originalOnly: true),
        sub.copyWith(error: 'Подписка вернула HTTP 502.'),
      ]) {
        client.subscriptions[0] = next;
        client.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text(_reason), findsNothing);
        expect(find.text(compare), findsNothing);
        expect(find.text('Проверить ответ подписки'), findsOneWidget);
      }
      expect(client.checks, [true]);
      expect(tester.takeException(), isNull);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'retry is legible and tappable on the $brightness import notice',
      (t) async {
        final theme = arenaTheme(brightness);
        await paste(t, theme: theme);
        final retry = find.text('Проверить полный список');
        final ink = DefaultTextStyle.of(t.element(retry)).style.color!
            .computeLuminance();
        final surface = theme.colorScheme.inverseSurface.computeLuminance();
        final ratio = (ink + .05) / (surface + .05);
        expect(
          ratio >= 4.5 || 1 / ratio >= 4.5,
          isTrue,
          reason: 'Retry contrast $ratio',
        );
        expect(
          t
              .getSize(
                find.ancestor(of: retry, matching: find.byType(TextButton)),
              )
              .height,
          greaterThanOrEqualTo(48),
        );
        await tap(t, 'Проверить полный список');
        expect(find.text('Проверить ответ'), findsOneWidget);
        expect(client.checks, isEmpty);
        await tap(t, 'Отмена');
      },
    );
  }

  testWidgets(
    'A partial import leaves time to read and dismiss without a request',
    (t) async {
      await paste(t);
      await t.pump(const Duration(seconds: 12));
      await t.pumpAndSettle();
      expect(
        find.text('Проверить полный список').hitTestable(),
        findsOneWidget,
      );
      final close = find.descendant(
        of: find.byType(SnackBar),
        matching: find.byType(IconButton),
      );
      expect(t.getSize(close).shortestSide, greaterThanOrEqualTo(48));
      await t.tap(close);
      await t.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
      expect(client.checks, isEmpty);
      expect(client.subscriptions.single.fullXray, isFalse);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'typed subscription leaves the editor before the provider replies',
    (tester) async {
      final pending = Completer<void>();
      await paste(tester, pending: pending, typed: true);
      final field = find.byKey(const ValueKey('arena-import-input'));
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(find.textContaining('private-token'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('private-token')), findsNothing);
      expect(client.subscriptions, isEmpty);
      pending.complete();
      await tester.pumpAndSettle();
      expect(client.subscriptions.single.url, _url);
      expect(find.textContaining('private-token'), findsNothing);
      expect(find.text('Проверить полный список'), findsOneWidget);
    },
  );

  testWidgets('late input cannot detach HTTP 503 from the submitted URL', (
    tester,
  ) async {
    final pending = Completer<void>();
    await paste(tester, pending: pending);
    const reason = 'Список Xray не принят. Подписка вернула HTTP 503.';
    client.reason = reason;
    final input = tester.widget<TextField>(
      find.byKey(const ValueKey('arena-import-input')),
    );
    expect(input.readOnly, isTrue);
    // Replay the last edit queued before the read-only rebuild.
    input.inputFormatters!.single.formatEditUpdate(
      TextEditingValue.empty,
      const TextEditingValue(text: 'x'),
    );
    pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('${client.lastImportSummary}\n$reason'), findsOneWidget);
    expect(find.text('Проверить полный список').hitTestable(), findsOneWidget);
    await tester.pump(const Duration(seconds: 19));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(client.checks, isEmpty);
    expect(client.subscriptions.single.url, _url);
  });

  testWidgets('busy source directs the user back to its card', (tester) async {
    await paste(tester);
    final id = client.subscriptions.single.id;
    client.updatingSubscriptions.add(id);
    client.notifyListeners();
    await tap(tester, 'Проверить полный список');
    expect(find.textContaining('Подписка обновляется'), findsOneWidget);
    expect(find.textContaining('в карточке подписки'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    expect(find.text('Проверить ответ'), findsNothing);
    client.updatingSubscriptions.remove(id);
    client.notifyListeners();
    await tester.pumpAndSettle();
    expect(client.checks, isEmpty);
  });

  for (final change in ['auto-update', 'replacement', 'deletion']) {
    testWidgets('stale notice after $change requires a fresh check', (t) async {
      await paste(t);
      final source = client.subscriptions.single;
      switch (change) {
        case 'auto-update':
          client.subscriptions[0] = source.copyWith(
            autoUpdate: !source.autoUpdate,
          );
        case 'replacement':
          client.subscriptions[0] = Subscription(
            id: source.id,
            title: 'Replacement',
            url: 'https://other.invalid/private-token',
          );
        case 'deletion':
          client.subscriptions.clear();
      }
      client.notifyListeners();
      await tap(t, 'Проверить полный список');
      expect(
        find.textContaining('Подписка изменилась или удалена'),
        findsOneWidget,
      );
      expect(find.textContaining('откройте её карточку'), findsOneWidget);
      expect(find.textContaining('private-token'), findsNothing);
      expect(find.text('Проверить ответ'), findsNothing);
      expect(client.checks, isEmpty);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('short paste offers an explicit full check without auto-retry', (
    tester,
  ) async {
    await paste(tester);
    expect(find.textContaining('4 из 4'), findsOneWidget);
    expect(find.textContaining(_reason), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    await tap(tester, 'Проверить полный список');
    expect(find.text(_reason), findsOneWidget);
    expect(
      tester
          .widget<ChoiceChip>(
            find.widgetWithText(ChoiceChip, 'Полный список Xray'),
          )
          .selected,
      isTrue,
    );
    expect(client.checks, isEmpty);
    await tap(tester, 'Проверить');
    expect(client.checks, [true]);
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    expect(find.text('Сохранить'), findsNothing);
    await tap(tester, 'Отмена');
  });

  testWidgets('initial HTTPS error also redacts provider text', (tester) async {
    await paste(tester, fail: true);
    expect(find.textContaining('HTTP 403'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    expect(client.checks, isEmpty);
  });

  testWidgets('review separates declined counts from the next request', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    client = _Client();
    addTearDown(client.dispose);
    const source = Subscription(
      id: 'a',
      title: 'Test',
      url: _url,
      error: 'Обновление получило меньше серверов (4 вместо 193). Проверьте ответ подписки.',
      declinedReply: DeclinedReply(
        received: 5,
        imported: 4,
        format: SubscriptionFormat.links,
      ),
    );
    client.subscriptions.add(source);
    reviewSubscription(tester.element(find.byType(Scaffold)), client, source);
    await tester.pumpAndSettle();
    expect(find.textContaining('4 вместо 193'), findsOneWidget);
    expect(find.textContaining('Распознано 5 · Дубликаты 1'), findsOneWidget);
    expect(find.textContaining('private-token'), findsNothing);
    expect(find.textContaining(_reason), findsNothing);
    expect(client.checks, isEmpty);
    await tap(tester, 'Отмена');
  });
}
