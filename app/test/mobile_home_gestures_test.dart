import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) => fail('Unexpected service request'),
      ) {
    state = 'disconnected';
    subscriptions.add(
      const Subscription(
        id: 'one',
        title: 'Север',
        url: 'https://feed.invalid',
        fullXray: true,
        importFormat: SubscriptionFormat.xray,
      ),
    );
    for (var i = 0; i < 193; i++) {
      profiles.add(
        parseProfile(
          'vless://synthetic@edge$i.invalid:443?security=tls&sni=front$i.invalid#Node$i',
          subscriptionId: 'one',
        ),
      );
    }
  }

  final choices = <int>[];
  Completer<void>? saving;
  int refreshes = 0;
  int toggles = 0;

  @override
  Future<void> select(int index) async {
    choices.add(index);
    if (saving case final pending?) await pending.future;
    selected = index;
    notifyListeners();
  }

  @override
  Future<void> updateSubscription(String id) async => refreshes++;

  @override
  Future<void> toggle() async => toggles++;
}

class _SwitchedWithWarning extends _Client {
  _SwitchedWithWarning() {
    state = 'running';
    status = {'activeProfile': profiles.first.fingerprint};
  }

  @override
  Future<void> activateProfile(int index) async {
    selected = index;
    status = {'activeProfile': profiles[index].fingerprint};
    message = 'Сервер переключён. Не удалось сохранить выбор профиля.';
    notifyListeners();
  }
}

void main() {
  final scroll = find.byKey(const ValueKey('home-feed'));
  final chosen = find.byKey(const ValueKey('quick-server'));

  Future<void> mount(WidgetTester t, _Client client) async {
    addTearDown(client.dispose);
    t.view.physicalSize = const Size(412, 915);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();
  }

  testWidgets('Home distinguishes identical server and subscription names', (
    t,
  ) async {
    final client = _Client();
    client.subscriptions[0] = client.subscriptions.single.copyWith(
      title: 'Node0',
    );
    await mount(t, client);
    final source = find.widgetWithText(TextButton, 'Node0');
    final serverLabel = t.getSemantics(chosen).label.split('\n');
    final sourceLabel = t.getSemantics(source).label.split('\n');
    expect(serverLabel.first, 'Node0');
    expect(serverLabel, contains('SNI · front0.invalid'));
    expect(sourceLabel.first, 'Подписка · Node0');
    expect(sourceLabel, contains('Серверов в подписке · 193'));
    expect(t.getSemantics(source).id, isNot(t.getSemantics(chosen).id));
    await t.tap(chosen);
    await t.pumpAndSettle();
    expect(find.text('Выбор сервера'), findsOneWidget);
    expect(client.toggles, 0);
  });

  testWidgets('The connection prompt and the power button share a tap guard', (
    t,
  ) async {
    final client = _Client();
    await mount(t, client);
    final power = find.byKey(const ValueKey('arena-power'));
    expect(t.getSemantics(power).label, 'Подключить VPN');
    final prompt = find.widgetWithText(FilledButton, 'Подключить');
    expect(t.getSize(prompt).shortestSide, greaterThanOrEqualTo(48));
    expect(
      t.getSemantics(prompt).getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
    );
    await t.tap(prompt);
    await t.pump();
    expect(client.toggles, 1);
    await t.tap(power);
    await t.pump(kDoubleTapTimeout);
    expect(client.toggles, 1);
    expect(client.choices, isEmpty);
    await t.tap(power);
    await t.pumpAndSettle();
    expect(client.toggles, 2);
  });

  testWidgets('An explicit stop prompt cancels a connection only once', (
    t,
  ) async {
    final client = _Client()..state = 'connecting';
    await mount(t, client);
    final stop = find.text('Нажмите, чтобы остановить подключение');
    await t.tap(stop);
    await t.tap(stop);
    await t.pumpAndSettle();
    expect(client.toggles, 1);
    expect(client.choices, isEmpty);
  });

  for (final verified in [true, false]) {
    testWidgets('A visible disconnect action works once, verified=$verified', (
      t,
    ) async {
      final client = _SwitchedWithWarning();
      client.status['verified'] = verified;
      await mount(t, client);
      final stop = find.widgetWithText(OutlinedButton, 'Отключить');
      expect(stop.hitTestable(), findsOneWidget);
      expect(t.getSize(stop).shortestSide, greaterThanOrEqualTo(48));
      expect(
        find.text('Доступ в интернет не проверен'),
        verified ? findsNothing : findsOneWidget,
      );
      await t.tap(stop);
      await t.pump();
      await t.tap(find.byKey(const ValueKey('arena-power')));
      await t.pumpAndSettle();
      expect(client.toggles, 1);
      expect(client.choices, isEmpty);
    });
  }

  testWidgets('The unverified status and timer cannot disconnect a tunnel', (
    t,
  ) async {
    final client = _SwitchedWithWarning();
    client.status['uptimeSeconds'] = 3182;
    await mount(t, client);
    await t.tapAt(t.getCenter(find.text('Доступ в интернет не проверен')));
    await t.pump(kDoubleTapTimeout);
    await t.tapAt(t.getCenter(find.text('00:53:02')));
    await t.pumpAndSettle();
    expect(client.toggles, 0);
    expect(client.choices, isEmpty);
  });

  testWidgets(
    'Assistive navigation separates the server switch from its info button',
    (t) async {
      final client = _Client();
      await mount(t, client);
      final row = find.byKey(ObjectKey(client.profiles[1]));
      final info = find.byTooltip('Параметры сервера №2');
      final server = t.getSemantics(row);
      final button = t.getSemantics(info);
      expect(server.id, isNot(button.id));
      expect(server.label.split('\n').first, '№2 · Node1');
      expect(server.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(button.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      await t.tap(row);
      await t.pumpAndSettle();
      expect(client.choices, [1]);
      final lines = t.getSemantics(chosen).label.split('\n');
      expect(lines.first, 'Node1');
      expect(lines, contains('SNI · front1.invalid'));
      expect(client.toggles, 0);
    },
  );

  Future<Finder> reveal(WidgetTester t, _Client client, int index) async {
    final target = find.byKey(ObjectKey(client.profiles[index]));
    await t.dragUntilVisible(
      target,
      scroll,
      const Offset(0, -450),
      maxIteration: 55,
    );
    await t.pumpAndSettle();
    return target;
  }

  testWidgets(
    'A second tap after jumping to the top cannot refresh the provider',
    (t) async {
      final client = _Client();
      await mount(t, client);
      final refresh = find.byKey(const ValueKey('home-refresh-one'));
      final point = t.getCenter(refresh);
      final target = await reveal(t, client, 166);
      final controller = t.widget<CustomScrollView>(scroll).controller!;
      controller.jumpTo(controller.offset + t.getCenter(target).dy - point.dy);
      await t.pump();
      expect(t.getRect(target).contains(point), isTrue);
      await t.tapAt(point);
      await t.pump();
      await t.pump(const Duration(milliseconds: 80));
      expect(client.selected, 166);
      expect(t.getRect(refresh).contains(point), isTrue);
      await t.tapAt(point);
      await t.pumpAndSettle();
      expect(client.refreshes, 0);
      expect(client.choices, [166]);
      await t.pump(kDoubleTapTimeout);
      await t.tap(refresh);
      await t.pumpAndSettle();
      expect(client.refreshes, 1);
    },
  );

  testWidgets(
    'Delayed selection cannot be superseded by another row or power',
    (t) async {
      final client = _Client()..saving = Completer<void>();
      await mount(t, client);
      final first = find.byKey(ObjectKey(client.profiles[1]));
      final second = find.byKey(ObjectKey(client.profiles[2]));
      await t.tap(first);
      await t.pump();
      await t.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
      await t.tapAt(t.getCenter(second));
      await t.tapAt(t.getCenter(find.byKey(const ValueKey('arena-power'))));
      await t.pump();
      expect(client.choices, [1]);
      expect(client.toggles, 0);
      client.saving!.complete();
      await t.pumpAndSettle();
      expect(client.selected, 1);
      expect(second.hitTestable(), findsOneWidget);
      await t.tap(second);
      await t.pumpAndSettle();
      expect(client.choices, [1, 2]);
      expect(client.selected, 2);
    },
  );

  testWidgets('An unsuccessful save unlocks selection even across tabs', (
    t,
  ) async {
    final client = _Client()..saving = Completer<void>();
    await mount(t, client);
    await t.tap(find.byKey(ObjectKey(client.profiles[1])));
    await t.pump();
    expect(client.selectingProfile, isTrue);
    expect(client.busy, isFalse);
    await t.tap(find.byType(NavigationDestination).at(1));
    await t.pump();
    await t.pump(kDoubleTapTimeout);
    await t.tap(find.byType(NavigationDestination).first);
    await t.pump();
    expect(find.text('Сохраняем выбор…'), findsOneWidget);
    await t.tapAt(t.getCenter(find.byKey(ObjectKey(client.profiles[2]))));
    expect(client.choices, [1]);
    client.saving!.completeError(const FormatException('Запись недоступна'));
    await t.pumpAndSettle();
    expect(client.profileSelectionLocked, isFalse);
    expect(client.selected, 0);
    client.saving = null;
    await t.tap(find.byKey(ObjectKey(client.profiles[2])));
    await t.pumpAndSettle();
    expect(client.choices, [1, 2]);
    expect(client.selected, 2);
    expect(t.takeException(), isNull);
  });

  testWidgets('A confirmed switch remains visible alongside a save failure', (
    t,
  ) async {
    final client = _SwitchedWithWarning();
    await mount(t, client);
    await t.tap(await reveal(t, client, 189));
    await t.pumpAndSettle();
    expect(client.activeProfile, client.profiles[189].fingerprint);
    expect(
      find.descendant(of: chosen, matching: find.text('Node189')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text(client.message),
      ),
      findsOneWidget,
    );
    expect(t.takeException(), isNull);
  });
}
