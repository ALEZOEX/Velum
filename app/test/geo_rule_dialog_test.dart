import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_style.dart';
import 'package:velum/client.dart';
import 'package:velum/route_dialogs.dart';
import 'package:velum/route_rules.dart';

class _Client extends VelumClient {
  _Client()
    : super.android(
        directory: Directory('unused'),
        request: (_, _) async => throw StateError('Unexpected command'),
      );

  RouteCatalog _catalog = const {};
  @override
  RouteCatalog get routeCatalog => _catalog;

  void install(RouteCatalog catalog) {
    _catalog = catalog;
    notifyListeners();
  }
}

void main() {
  late _Client client;
  RouteRule? saved;

  Future<void> open(WidgetTester tester, RouteRule rule) async {
    saved = null;
    client = _Client();
    addTearDown(client.dispose);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(theme: arenaTheme(Brightness.dark), home: const Scaffold()),
    );
    editRouteRule(
      tester.element(find.byType(Scaffold)),
      client,
      existing: rule,
    ).then((value) => saved = value);
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pumpAndSettle();
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  testWidgets('a missing GeoSite stays selected until reinstalled', (
    tester,
  ) async {
    const rule = {
      'type': 'geosite',
      'value': 'missing_site',
      'action': 'block',
    };
    await open(tester, rule);
    expect(find.text('GeoSite'), findsOneWidget);
    expect(find.textContaining('missing_site'), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).enabled,
      isFalse,
    );
    expect(saved, isNull);

    client.install({
      'geosite': {'missing_site'},
    });
    await tester.pumpAndSettle();
    expect(find.text('missing_site'), findsOneWidget);
    expect(find.textContaining('Установите'), findsNothing);
    await tap(tester, find.text('Сохранить'));
    expect(saved, rule);
  });

  testWidgets('a replacement must belong to the same GeoIP catalog', (
    tester,
  ) async {
    const rule = {'type': 'geoip', 'value': 'old', 'action': 'proxy'};
    await open(tester, rule);
    client.install({
      'geosite': {'old'},
      'geoip': {'new'},
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('GeoIP «old»'), findsOneWidget);
    await tap(tester, find.byType(DropdownButtonFormField<String>).at(1));
    await tap(tester, find.text('new').last);
    expect(find.textContaining('Установите'), findsNothing);
    client.install({});
    await tester.pumpAndSettle();
    expect(find.textContaining('GeoIP «new»'), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);
    client.install({
      'geoip': {'new'},
    });
    await tester.pumpAndSettle();
    await tap(tester, find.text('Сохранить'));
    expect(saved, {...rule, 'value': 'new'});
  });
}
