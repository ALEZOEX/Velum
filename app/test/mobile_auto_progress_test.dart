import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/imports.dart';
import 'package:velum/mobile_quick_actions.dart';

class _Socket extends Fake implements Socket {
  @override
  void destroy() {}
}

class _Client extends VelumClient {
  _Client(DaemonRequest request)
    : super.android(directory: Directory('unused'), request: request) {
    state = 'disconnected';
    subscriptions.add(
      Subscription(id: 'a', title: 'Source', url: 'https://feed.invalid'),
    );
    for (var i = 0; i < 193; i++) {
      profiles.add(
        parseProfile(
          'socks5://secret:private@host$i.invalid:1080#Node$i',
          subscriptionId: 'a',
        ),
      );
    }
    selected = 0;
  }

  @override
  List<Profile> providerAutoCandidates(Subscription source) =>
      profiles.take(191).toList();

  @override
  Future<bool> selectAutomatic(
    Profile source,
    Profile target, {
    required bool Function() allowed,
  }) async => fail('Unexpected selection');
}

void main() {
  for (final size in [const Size(320, 640), const Size(640, 320)]) {
    for (final outcome in ['cancel', 'deadline', 'failure', 'offline']) {
      testWidgets('Auto $outcome at $size', (t) async {
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        t.platformDispatcher.textScaleFactorTestValue = 1.6;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        final pending = Completer<Map<String, dynamic>>();
        final calls = <String>[];
        final client = _Client((method, body) async {
          calls.add(method);
          if (method == 'cancelProxyCheck') return {'cancelled': true};
          if (method != 'proxyCheck') throw StateError(method);
          if (outcome == 'deadline') return pending.future;
          if (calls.length == 2 && outcome != 'failure') return pending.future;
          return {};
        });
        addTearDown(client.dispose);
        var dials = 0;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: MobileQuickActions(
                  client: client,
                  connect: (host, port) async {
                    dials++;
                    if (outcome == 'offline') {
                      throw const SocketException('offline');
                    }
                    return ConnectionTask.fromSocket(
                      Future<Socket>.value(_Socket()),
                      () {},
                    );
                  },
                ),
              ),
            ),
          ),
        );
        Future<void> tap(Finder item) async {
          await t.ensureVisible(item);
          await t.pumpAndSettle();
          await t.tap(item);
          await t.pumpAndSettle();
        }

        await tap(find.text('Автоподбор'));
        expect(find.textContaining('30 с'), findsOneWidget);
        expect(dials, 0);
        await tap(find.text('Проверить через серверы'));
        expect(dials, 191);
        expect(find.textContaining('private'), findsNothing);
        if (outcome == 'offline') {
          expect(calls, isEmpty);
          expect(
            find.textContaining('нет кандидатов для HTTPS'),
            findsOneWidget,
          );
        } else if (outcome == 'failure') {
          expect(calls, List.filled(6, 'proxyCheck'));
          expect(
            find.textContaining(
              'Проверено 6 из 6 · HTTPS не прошёл · выбор не изменён',
            ),
            findsOneWidget,
          );
        } else {
          if (outcome == 'deadline') await t.pump(const Duration(seconds: 14));
          await t.pump(const Duration(seconds: 2));
          final stop = find.textContaining(
            'Отмена · HTTPS 1 из 6 · до ${outcome == 'deadline' ? 14 : 28} с',
          );
          expect(stop, findsOneWidget);
          if (outcome == 'cancel') {
            await tap(stop);
          } else {
            await t.pump(const Duration(seconds: 12));
            await t.pump(const Duration(seconds: 2));
            await t.pumpAndSettle();
            expect(
              find.textContaining('Время проверки HTTPS истекло'),
              findsOneWidget,
            );
          }
          pending.complete({'latencyMs': 1});
          await t.pumpAndSettle();
          expect(
            calls,
            outcome == 'deadline'
                ? [
                    'proxyCheck',
                    'cancelProxyCheck',
                    'proxyCheck',
                    'cancelProxyCheck',
                    'proxyCheck',
                    'cancelProxyCheck',
                  ]
                : ['proxyCheck', 'proxyCheck', 'cancelProxyCheck'],
          );
          expect(stop, findsNothing);
        }
        expect(client.selected, 0);
        expect(t.takeException(), isNull);
      });
    }
  }
}
