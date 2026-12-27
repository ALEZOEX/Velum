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
const _subscription = 'https://sub.example.org/feed?token=synthetic-secret';

class _Client extends Fake with ChangeNotifier implements VelumClient {
  @override
  final profiles = [const Profile(_server, 'Test')];
  final imports = <String>[];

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
  }

  void clearProfiles() {
    profiles.clear();
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.velum/vpn');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _Client client;

  setUp(() {
    client = _Client();
    messenger.setMockMethodCallHandler(channel, (_) async => _subscription);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    client.dispose();
  });

  test('QR checks decoded display names and VMess endpoints', () {
    String vmess(String host, String name) {
      final json = jsonEncode({
        'add': host,
        'port': 443,
        'id': 'synthetic-secret',
        'ps': name,
      });
      return 'vmess://${base64.encode(utf8.encode(json))}';
    }

    expect(describeMobileQr('$_server#Lab%20QR').protocol, 'TROJAN');
    expect(describeMobileQr(vmess('test.example', 'Тест 1')).protocol, 'VMESS');
    for (final payload in [
      '$_server#Lab%E2%80%AEname',
      '$_server#Lab%09name',
      vmess('test.example', 'Lab\nname'),
      vmess('test\u2067.example', 'Lab'),
    ]) {
      expect(
        () => describeMobileQr(payload),
        throwsA(
          isA<FormatException>()
              .having((e) => e.source, 'source', isNull)
              .having(
                (e) => e.message,
                'message',
                isNot(contains('synthetic-secret')),
              ),
        ),
      );
    }
  });

  Future<void> showProfile(WidgetTester tester, _Client owner) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      MaterialApp(
        home: MobileProfileQr(client: owner, profile: owner.profiles.single),
      ),
    );
  }

  Future<void> reveal(WidgetTester tester) async {
    await tester.tap(find.text('Показать'));
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsOneWidget);
  }

  testWidgets('covering the QR dialog clears the code until new consent', (
    tester,
  ) async {
    await showProfile(tester, client);
    await reveal(tester);
    final overlay = showDialog<void>(
      context: tester.element(find.byType(MobileProfileQr)),
      builder: (_) => const AlertDialog(title: Text('Другой диалог')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView, skipOffstage: false), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await overlay;
    expect(find.byType(QrImageView), findsNothing);
    await reveal(tester);
  });

  testWidgets('a replacement client needs fresh consent and owns updates', (
    tester,
  ) async {
    await showProfile(tester, client);
    await reveal(tester);
    final replacement = _Client();
    addTearDown(replacement.dispose);
    await showProfile(tester, replacement);
    expect(find.byType(QrImageView), findsNothing);
    await reveal(tester);
    replacement.clearProfiles();
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsNothing);
    expect(find.textContaining('изменился или удалён'), findsOneWidget);
  });

  Future<BuildContext> mountImport(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Черновик'))),
    );
    return tester.element(find.text('Черновик'));
  }

  testWidgets('a repeated confirmation cannot pop the import dialog', (
    tester,
  ) async {
    final home = await mountImport(tester);
    final dialog = showDialog<void>(
      context: home,
      builder: (_) => const AlertDialog(title: Text('Импорт')),
    );
    await tester.pumpAndSettle();
    final pending = importMobileQr(tester.element(find.text('Импорт')), client);
    await tester.pumpAndSettle();
    final confirm = tester
        .widget<FilledButton>(find.byType(FilledButton))
        .onPressed!;
    confirm();
    confirm();
    await tester.pumpAndSettle();
    expect(await pending, isTrue);
    expect(client.imports, [_subscription]);
    expect(find.text('Импорт'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('only foreground consent can start a subscription request', (
    tester,
  ) async {
    final context = await mountImport(tester);
    final pending = importMobileQr(context, client);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.tap(find.text('Загрузить'));
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(await pending, isFalse);
    expect(client.imports, isEmpty);
  });

  testWidgets('busy scanner errors are distinct and never expose QR data', (
    tester,
  ) async {
    final context = await mountImport(tester);
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'qr_busy', message: _subscription);
    });
    await expectLater(
      importMobileQr(context, client, camera: true),
      throwsA(
        isA<FormatException>()
            .having((e) => e.message, 'message', contains('Уже идёт чтение'))
            .having(
              (e) => e.toString(),
              'error',
              isNot(contains('synthetic-secret')),
            ),
      ),
    );
    expect(client.imports, isEmpty);
  });

  testWidgets('a late native failure is ignored after disposal', (
    tester,
  ) async {
    final context = await mountImport(tester);
    final reading = Completer<String?>();
    messenger.setMockMethodCallHandler(channel, (_) => reading.future);
    final pending = importMobileQr(context, client);
    await tester.pumpWidget(const SizedBox.shrink());
    reading.completeError(
      PlatformException(code: 'qr_invalid', message: _server),
    );
    await tester.pumpAndSettle();
    expect(await pending, isFalse);
    expect(client.imports, isEmpty);
  });
}
