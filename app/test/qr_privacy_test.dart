import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:velum/client.dart';
import 'package:velum/mobile_profile_qr.dart';
import 'package:velum/mobile_qr_import.dart';

const _server = 'trojan://synthetic-secret@192.0.2.1:443';
const _link = 'https://sub.example.org/feed?token=synthetic-secret';

class _Client extends Fake with ChangeNotifier implements VelumClient {
  @override
  final profiles = [const Profile(_server, 'Test')];
  final imports = <String>[];
  Completer<void>? saving;

  @override
  int indexOf(Profile profile) => profiles.indexOf(profile);

  @override
  String exportProfile(int index) => profiles[index].uri;

  @override
  Future<void> importText(
    String text, {
    String? title,
    String? userAgent,
    bool? fullXray,
    bool resetSourceFormat = false,
  }) async {
    imports.add(text);
    await saving?.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/vpn');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _Client client;

  setUp(() => client = _Client());
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    client.dispose();
  });

  Future<BuildContext> home(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Импорт'))),
    );
    return tester.element(find.text('Импорт'));
  }

  testWidgets('an inactive or disposed screen cannot request the camera', (
    tester,
  ) async {
    final context = await home(tester);
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (_) async {
      calls++;
      return null;
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(await importMobileQr(context, client, camera: true), isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(await importMobileQr(context, client, camera: true), isFalse);
    expect(calls, 0);
  });

  testWidgets('a cancelled scan releases the QR picker for a fresh attempt', (
    tester,
  ) async {
    final context = await home(tester);
    final scan = Completer<String?>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'scanQr' ? await scan.future : _link;
    });
    final first = importMobileQr(context, client, camera: true);
    final duplicate = importMobileQr(context, client);
    await tester.pumpAndSettle();
    expect(calls, ['scanQr']);
    expect(await duplicate, isFalse);
    scan.complete(null);
    await tester.pumpAndSettle();
    expect(await first, isFalse);
    expect(client.imports, isEmpty);

    final retry = importMobileQr(context, client);
    await tester.pumpAndSettle();
    expect(calls, ['scanQr', 'pickQr']);
    await tester.tap(find.text('Загрузить'));
    await tester.pumpAndSettle();
    expect(await retry, isTrue);
    expect(client.imports, [_link]);
  });

  testWidgets('a pending subscription import cannot start another scan', (
    tester,
  ) async {
    final context = await home(tester);
    final save = client.saving = Completer<void>();
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      return _link;
    });
    final dialog = showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('Первый импорт')),
    );
    await tester.pumpAndSettle();
    final first = importMobileQr(
      tester.element(find.text('Первый импорт')),
      client,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Загрузить'));
    await tester.pumpAndSettle();
    expect(client.imports, [_link]);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await dialog;
    final duplicate = importMobileQr(context, client, camera: true);
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(await duplicate, isFalse);
    save.complete();
    await tester.pumpAndSettle();
    expect(await first, isTrue);
    expect(client.imports, [_link]);
  });

  testWidgets('an outgoing dialog immediately drops the private QR image', (
    tester,
  ) async {
    final context = await home(tester);
    final dialog = showDialog<void>(
      context: context,
      builder: (_) =>
          MobileProfileQr(client: client, profile: client.profiles.single),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Показать'));
    await tester.pumpAndSettle();
    final image = find.byType(QrImageView, skipOffstage: false);
    expect(image, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(MobileProfileQr, skipOffstage: false), findsOneWidget);
    expect(image, findsNothing);
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('UTF-8 overflow stays private and a replacement profile works', (
    tester,
  ) async {
    await home(tester);
    final data = '$_server#${'x' * (2950 - _server.length)}я';
    expect(utf8.encode(data), hasLength(2953));
    Future<void> reveal(String uri) async {
      final profile = client.profiles[0] = Profile(uri, 'QR');
      await tester.pumpWidget(
        MaterialApp(
          home: MobileProfileQr(client: client, profile: profile),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(QrImageView), findsNothing);
      await tester.tap(find.text('Показать'));
      await tester.pumpAndSettle();
    }

    expect(describeMobileQr(data).protocol, 'TROJAN');
    expect(
      () => describeMobileQr('${data}a'),
      throwsA(
        isA<FormatException>()
            .having((error) => error.source, 'source', isNull)
            .having(
              (error) => error.message,
              'message',
              isNot(contains('synthetic-secret')),
            ),
      ),
    );
    await reveal('${data}a');
    expect(find.textContaining('слишком длинный'), findsOneWidget);
    expect(find.textContaining('synthetic-secret'), findsNothing);
    expect(find.byType(QrImageView), findsNothing);
    await reveal(data);
    expect(find.byType(QrImageView), findsOneWidget);
    expect(find.bySemanticsLabel('QR-код профиля'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
