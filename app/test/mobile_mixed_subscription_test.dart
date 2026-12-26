import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile.dart';

class _Http extends Fake implements HttpClient {
  final requests = <Uri>[];

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests.add(url);
    final rows = List.generate(188, (i) {
      final provider = i.isEven ? 'north' : 'south';
      final options = i.isEven
          ? 'security=reality&type=tcp&fp=chrome&pbk=${'A' * 43}&sid=abcd'
          : 'security=tls&type=xhttp&host=edge.invalid';
      return 'vless://synthetic@192.0.2.1:443?$options&sni=$provider$i.invalid#$provider-$i';
    });
    final body = requests.length == 1 ? rows : rows.reversed;
    return _Request(base64.encode(utf8.encode(body.join('\n'))));
  }

  @override
  void close({bool force = false}) {}
}

class _Headers extends Fake implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  String? value(String name) => null;
}

class _Request extends Fake implements HttpClientRequest {
  _Request(this.body);
  final String body;
  @override
  bool followRedirects = true;
  @override
  final headers = _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(body);
}

class _Response extends Fake implements HttpClientResponse {
  _Response(this.body);
  final String body;
  @override
  int get statusCode => 200;
  @override
  final headers = _Headers();
  @override
  Stream<List<int>> timeout(
    Duration timeLimit, {
    void Function(EventSink<List<int>> sink)? onTimeout,
  }) => Stream.value(utf8.encode(body));
}

// Run real file writes outside the widget test's fake clock.
class _Client extends VelumClient {
  _Client(Directory directory)
    : io = Zone.current,
      super.android(
        directory: directory,
        request: (_, _) => throw StateError('Unexpected platform call'),
      );

  final Zone io;
  final http = _Http();
  late Future<void> pending;

  Future<void> perform(Future<void> Function() action) => pending = io.run(
    () => HttpOverrides.runZoned(action, createHttpClient: (_) => http),
  );

  @override
  Future<void> importText(String text, {String? title}) =>
      perform(() => super.importText(text, title: title));

  @override
  Future<void> updateSubscription(String id) =>
      perform(() => super.updateSubscription(id));

  @override
  Future<void> activateProfile(int index) =>
      perform(() => super.activateProfile(index));
}

void main() {
  testWidgets('Mixed subscription keeps both providers and SNI after refresh', (
    t,
  ) async {
    final client = (await t.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('velum-mixed-');
      return _Client(directory)..state = 'disconnected';
    }))!;
    addTearDown(() async {
      client.dispose();
      await client.directory.delete(recursive: true);
    });
    t.view.physicalSize = const Size(420, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MobileApp(client: client));
    await t.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pumpAndSettle();
    }

    Future<void> commit(Finder target) async {
      await tap(target);
      await t.runAsync(() => client.pending);
      await t.pumpAndSettle();
      await t.pump(const Duration(seconds: 5));
      await t.pumpAndSettle();
    }

    const url = 'https://mixed.invalid/list';
    await tap(find.byTooltip('Добавить сервер или подписку'));
    await t.enterText(find.byKey(const ValueKey('arena-import-input')), url);
    await t.pumpAndSettle();
    await commit(find.text('Добавить провайдера'));
    expect(client.profiles, hasLength(188));
    final id = client.subscriptions.single.id;
    await tap(find.byType(NavigationDestination).at(2));
    await commit(find.text('Обновить'));
    expect(client.http.requests, [Uri.parse(url), Uri.parse(url)]);
    expect(client.subscriptions.single.id, id);
    expect(
      client.profiles.where((p) => p.subscriptionId == id),
      hasLength(188),
    );
    expect(
      client.profiles.map((p) => p.sni),
      unorderedEquals(
        List.generate(188, (i) => '${i.isEven ? 'north' : 'south'}$i.invalid'),
      ),
    );
    await tap(find.byType(NavigationDestination).first);
    await tap(find.byKey(const ValueKey('quick-server')));
    await t.enterText(find.byType(TextField), 'south185.invalid');
    await t.pumpAndSettle();
    await commit(find.widgetWithText(ListTile, 'south-185'));
    expect(client.profiles[client.selected].sni, 'south185.invalid');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('quick-server')),
        matching: find.text('south-185'),
      ),
      findsOneWidget,
    );
  });
}
