import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/network_mode_control.dart';
import 'package:velum/windows_service_install.dart';

class _WindowsClient extends VelumClient {
  _WindowsClient(DaemonRequest request)
    : super(directory: Directory.systemTemp, daemonRequest: request);

  final installation = Completer<void>();
  int launches = 0;

  @override
  bool get usesWindowsService => true;

  @override
  Future<void> runWindowsServiceInstaller() {
    launches++;
    return installation.future;
  }
}

const _ready = {
  'serviceMode': 'windows-service',
  'state': 'disconnected',
  'tunAllowed': true,
};

Future<void> _open(WidgetTester tester, _WindowsClient client) async {
  addTearDown(client.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: NetworkModeControl(client: client)),
    ),
  );
  await tester.tap(find.text('Как включить VPN для всей системы'));
  await tester.pumpAndSettle();
  expect(find.text('Системный туннель TUN (Windows)'), findsOneWidget);
}

void main() {
  testWidgets(
    'Reopening the dialog can recheck an installed service without UAC',
    (tester) async {
      final status = Completer<Map<String, dynamic>>();
      var checks = 0;
      final client = _WindowsClient((path, _) async {
        expect(path, 'status');
        if (++checks == 1) throw const FileSystemException('denied');
        return status.future;
      });
      await _open(tester, client);
      await tester.tap(find.text('Установить службу'));
      client.installation.complete();
      await tester.pumpAndSettle();
      expect(find.text('Проверить доступ'), findsOneWidget);
      expect(find.text('Проверить службу'), findsNothing);
      await tester.tap(find.text('Закрыть'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Как включить VPN для всей системы'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Проверить службу'));
      await tester.tap(find.text('Установить службу'));
      await tester.pump();
      expect(find.text('Проверяем доступ к службе…'), findsOneWidget);
      expect(checks, 2);
      expect(client.launches, 1);
      status.complete(_ready);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Служба Velum запущена и доступна.'), findsOneWidget);
      expect(client.launches, 1);
      expect(client.tunAllowed, isTrue);
      expect(client.running, isFalse);
    },
  );

  testWidgets('A failed check before setup keeps installation available', (
    tester,
  ) async {
    var checks = 0;
    final client = _WindowsClient((path, _) async {
      expect(path, 'status');
      if (++checks == 1) return {..._ready, 'serviceMode': 'console'};
      return _ready;
    });
    await _open(tester, client);
    await tester.tap(find.text('Проверить службу'));
    await tester.pumpAndSettle();
    expect(client.launches, 0);
    expect(find.textContaining('Установка завершена'), findsNothing);
    expect(
      find.textContaining('Не удалось подтвердить доступ'),
      findsOneWidget,
    );
    expect(find.text('Проверить службу'), findsOneWidget);
    await tester.tap(find.text('Установить службу'));
    client.installation.complete();
    await tester.pumpAndSettle();
    expect(client.launches, 1);
    expect(checks, 2);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('Only one UAC prompt can run and cancellation remains visible', (
    tester,
  ) async {
    final client = _WindowsClient((_, _) async => _ready);
    await _open(tester, client);
    final install = find.text('Установить службу');
    await tester.tap(install);
    await tester.tap(install);
    await tester.pump();
    expect(client.launches, 1);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    expect(find.textContaining('Ждём запуска службы'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    client.installation.completeError(windowsServiceInstallError(0x20564C02));
    await tester.pumpAndSettle();
    expect(find.textContaining('Запрос UAC отменён'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNotNull,
    );
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('A live service cannot mask rejection of a different UAC user', (
    tester,
  ) async {
    final status = Completer<Map<String, dynamic>>();
    final requests = <String>[];
    final client = _WindowsClient((path, _) {
      requests.add(path);
      return status.future;
    });
    await _open(tester, client);
    final poll = client.refresh();
    await tester.tap(find.text('Установить службу'));
    await tester.pump();
    status.complete(_ready);
    await poll;
    await tester.pumpAndSettle();
    expect(client.tunAllowed, isTrue);
    client.installation.completeError(windowsServiceInstallError(0x20564C01));
    await tester.pumpAndSettle();

    expect(requests, ['status']);
    expect(client.launches, 1);
    expect(client.tunAllowed, isTrue);
    expect(find.textContaining('другая учётная запись'), findsOneWidget);
    expect(find.text('Установить службу'), findsOneWidget);
    expect(find.text('Проверить доступ'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('SCM success with unreadable token allows recheck without UAC', (
    tester,
  ) async {
    var checks = 0;
    final client = _WindowsClient((path, _) async {
      expect(path, 'status');
      if (++checks == 1) throw const FileSystemException('denied');
      return _ready;
    });
    await _open(tester, client);
    await tester.tap(find.text('Установить службу'));
    client.installation.complete();
    await tester.pumpAndSettle();
    expect(client.state, 'offline');
    expect(find.textContaining('доступа к токену'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.text('Проверить доступ'));
    await tester.pumpAndSettle();
    expect(client.launches, 1);
    expect(checks, 2);
    expect(client.tunAllowed, isTrue);
    expect(client.running, isFalse);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Служба Velum запущена и доступна.'), findsOneWidget);
  });

  testWidgets('A pending installation only closes after TUN service status', (
    tester,
  ) async {
    final status = Completer<Map<String, dynamic>>();
    final client = _WindowsClient((_, _) => status.future);
    await _open(tester, client);
    await tester.tap(find.text('Установить службу'));
    client.installation.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    status.complete(_ready);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Служба Velum запущена и доступна.'), findsOneWidget);
    expect(client.tunAllowed, isTrue);
  });

  test(
    'An old poll cannot validate or overwrite a failed new status',
    () async {
      final old = Completer<Map<String, dynamic>>();
      final fresh = Completer<Map<String, dynamic>>();
      final started = Completer<void>();
      var checks = 0;
      final client = _WindowsClient((_, _) async {
        if (++checks == 1) return old.future;
        started.complete();
        return fresh.future;
      });
      addTearDown(client.dispose);
      final pending = client.refresh();
      client.installation.complete();
      final verification = expectLater(
        client.installWindowsService(),
        throwsA(isA<WindowsServiceUnavailable>()),
      );
      await started.future.timeout(const Duration(seconds: 2));
      old.complete(_ready);
      await pending;
      expect(client.tunAllowed, isFalse);
      fresh.completeError(const FormatException('denied'));
      await verification;
      expect(checks, 2);
      expect(client.tunAllowed, isFalse);
      expect(client.state, 'offline');
    },
  );

  test(
    'A console daemon and a service without TUN cannot confirm installation',
    () async {
      for (final status in [
        {..._ready, 'serviceMode': 'console'},
        {..._ready, 'tunAllowed': false},
      ]) {
        final client = _WindowsClient((_, _) async => status);
        addTearDown(client.dispose);
        client.installation.complete();
        await expectLater(
          client.installWindowsService(),
          throwsA(isA<WindowsServiceUnavailable>()),
        );
      }
    },
  );
}
