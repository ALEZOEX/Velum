import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:velum/arena_settings.dart';
import 'package:velum/client.dart';
import 'package:velum/main.dart';
import 'package:velum/linux_service.dart';
import 'package:velum/network_mode_control.dart';

class ModeClient extends VelumClient {
  ModeClient() : super(directory: Directory.systemTemp);
  LinuxInstallMode installMode = LinuxInstallMode.terminal;
  int attempts = 0;

  @override
  Future<LinuxInstallMode> linuxInstallMode() async => installMode;

  @override
  Future<void> installLinuxService() async {
    attempts++;
    throw const FormatException('Авторизация отменена пользователем.');
  }

  int serviceChecks = 0;
  bool supportsProcessRules = false;
  bool installed = false;
  bool localConsole = false;

  @override
  bool get ownsLinuxConsole => localConsole;

  @override
  bool get canStopLinuxConsole => localConsole && state == 'disconnected';

  @override
  Future<void> refresh() async {
    if (installed) {
      state = 'disconnected';
      status = {
        'tunAllowed': true,
        'serviceMode': 'systemd',
        'linuxTunUdpLeaseVersion': 2,
        if (supportsProcessRules) 'linuxServiceOwnerVersion': 1,
      };
      notifyListeners();
    }
  }

  @override
  Future<void> saveSettings(Map<String, dynamic> value) async {
    settings.addAll(value);
    notifyListeners();
  }

  @override
  Future<LinuxServiceState> checkLinuxServiceState() async {
    serviceChecks++;
    if (!installed) return LinuxServiceState.notInstalled;
    return tunAllowed
        ? LinuxServiceState.running
        : LinuxServiceState.unavailable;
  }
}

void main() {
  Future<void> mount(WidgetTester tester, ModeClient client) async {
    tester.view.physicalSize = const Size(480, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: NetworkModeControl(client: client)),
      ),
    );
  }

  testWidgets(
    'Unavailable proxy without a desktop environment has no empty placeholder',
    (tester) async {
      final client = ModeClient();
      addTearDown(client.dispose);
      await mount(tester, client);
      expect(find.text('Системный прокси недоступен'), findsOneWidget);
      expect(find.textContaining('()'), findsNothing);
    },
  );

  testWidgets(
    'Running proxy shows system traffic warning and actual endpoint',
    (tester) async {
      final client = ModeClient()
        ..state = 'running'
        ..mode = 'proxy'
        ..status = {
          'tunAllowed': false,
          'verified': true,
          'proxy': '127.0.0.1:2080',
        };
      await mount(tester, client);
      expect(
        find.textContaining('Системный трафик не перенаправляется'),
        findsOneWidget,
      );
      expect(find.text('SOCKS5 / HTTP: 127.0.0.1:2080'), findsOneWidget);
      expect(
        tester
            .widget<DropdownButton<String>>(
              find.byKey(const ValueKey('network-mode-picker')),
            )
            .onChanged,
        isNull,
      );
      await tester.pumpWidget(const SizedBox());
      client.dispose();
    },
  );
  testWidgets(
    'TUN selection requires capability and persists configured mode when available',
    (tester) async {
      final client = ModeClient()..state = 'disconnected';
      await mount(tester, client);
      var picker = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('network-mode-picker')),
      );
      expect(
        picker.items!.singleWhere((item) => item.value == 'tun').enabled,
        false,
      );
      expect(find.text('Как включить VPN для всей системы'), findsOneWidget);
      client.status = {'tunAllowed': true};
      client.notifyListeners();
      await tester.pumpAndSettle();
      picker = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('network-mode-picker')),
      );
      expect(
        picker.items!.singleWhere((item) => item.value == 'tun').enabled,
        true,
      );
      await tester.tap(find.byKey(const ValueKey('network-mode-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Весь трафик · TUN').last);
      await tester.pumpAndSettle();
      expect(client.settings['mode'], 'tun');
      expect(find.text('Системный туннель TUN'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      client.dispose();
    },
  );
  testWidgets('Main connection mode explanation fits a narrow desktop', (
    tester,
  ) async {
    final client = ModeClient()..state = 'disconnected';
    client.profiles.add(
      const Profile(
        'vless://00000000-0000-4000-8000-000000000001@192.0.2.1:443',
        'Test',
        id: 'test',
      ),
    );
    tester.view.physicalSize = const Size(480, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(VelumApp(client: client, initialize: false));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('network-mode-status')), findsOneWidget);
    expect(
      find.textContaining('Системный трафик не перенаправляется'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    client.dispose();
  });
  testWidgets('Stop the local proxy before offering the installer', (
    tester,
  ) async {
    final client = ModeClient()
      ..state = 'disconnected'
      ..localConsole = true;
    addTearDown(() {
      client.localConsole = false;
      client.dispose();
    });
    await mount(tester, client);
    expect(find.text('Остановить локальный режим'), findsOneWidget);
    await tester.tap(find.text('Как включить VPN для всей системы'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Локальный режим занимает порт'),
      findsOneWidget,
    );
    expect(find.text('Скопировать команду'), findsNothing);
    expect(find.text('Установить через Polkit'), findsNothing);
    expect(find.text('Закрыть'), findsOneWidget);
  }, skip: !Platform.isLinux);

  for (final installed in [false, true]) {
    testWidgets(
      'Settings opens Linux service before and after TUN is ready ($installed)',
      (tester) async {
        final client = ModeClient()
          ..installed = installed
          ..state = 'disconnected'
          ..status = {'tunAllowed': installed};
        addTearDown(client.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ArenaSettings(
                client: client,
                onRouting: () {},
                onLogs: () {},
                onSubscriptions: () {},
                advancedSettings: const SizedBox(),
              ),
            ),
          ),
        );
        final service = find.text('Служба Velum');
        expect(service, findsOneWidget);
        expect(client.serviceChecks, 0);
        await tester.ensureVisible(service);
        await tester.tap(service);
        await tester.pumpAndSettle();
        expect(client.serviceChecks, 1);
        expect(find.text('Управление службой Linux'), findsOneWidget);
        if (installed) {
          expect(find.text('Как обновить службу'), findsOneWidget);
          final stop = find.widgetWithText(OutlinedButton, 'Остановить службу');
          expect(tester.widget<OutlinedButton>(stop).onPressed, isNotNull);
          client.state = 'running';
          client.notifyListeners();
          await tester.pumpAndSettle();
          expect(tester.widget<OutlinedButton>(stop).onPressed, isNull);
          expect(find.textContaining('отключите VPN'), findsOneWidget);
        } else {
          expect(find.text('Скопировать команду'), findsOneWidget);
        }
        await tester.tap(find.text('Закрыть'));
        await tester.pumpAndSettle();
        expect(find.text('Управление службой Linux'), findsNothing);
        expect(service, findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      skip: !Platform.isLinux,
    );
  }

  for (final mode in [LinuxInstallMode.polkit, LinuxInstallMode.unsafe]) {
    testWidgets('Linux install actions for $mode', (tester) async {
      final client = ModeClient()
        ..state = 'disconnected'
        ..installMode = mode;
      await mount(tester, client);
      await tester.tap(find.text('Как включить VPN для всей системы'));
      await tester.pumpAndSettle();
      final trusted = mode == LinuxInstallMode.polkit;
      expect(
        find.text('Установить через Polkit'),
        trusted ? findsOneWidget : findsNothing,
      );
      expect(find.text('Скопировать команду'), findsNothing);
      if (!trusted) {
        expect(find.textContaining('Проверьте сумму архива'), findsOneWidget);
        expect(find.textContaining('sudo'), findsNothing);
      } else {
        await tester.tap(find.text('Установить через Polkit'));
        await tester.pumpAndSettle();
        expect(client.attempts, 1);
        expect(find.text('Авторизация отменена пользователем.'), findsOneWidget);
        expect(find.text('Установить через Polkit'), findsOneWidget);
        // The installer can change during a second authorization attempt.
        client.installMode = LinuxInstallMode.unsafe;
        await tester.tap(find.text('Установить через Polkit'));
        await tester.pumpAndSettle();
        expect(client.attempts, 2);
        expect(find.text('Установить через Polkit'), findsNothing);
        expect(find.text('Скопировать команду'), findsNothing);
      }
    }, skip: !Platform.isLinux);
  }

  testWidgets('Service management dialog shows Linux states', (tester) async {
    final client = ModeClient()..state = 'disconnected';
    await mount(tester, client);
    await tester.tap(find.text('Как включить VPN для всей системы'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(client.serviceChecks, 1);
    expect(find.text('Управление службой Linux'), findsOneWidget);
    expect(find.text('Служба не установлена'), findsOneWidget);
    expect(find.text('Как обновить службу'), findsNothing);
    expect(find.text('Скопировать команду'), findsOneWidget);
    expect(find.text('Установить через Polkit'), findsNothing);
    client.installed = true;
    await tester.tap(find.text('Проверить службу'));
    await tester.pumpAndSettle();
    expect(client.serviceChecks, 2);
    expect(find.text('Служба активна: TUN готов'), findsOneWidget);
    expect(find.text(VelumClient.linuxServiceOwnerNotice), findsOneWidget);
    expect(find.text('Перезапустить службу'), findsNothing);
    final copy = find.text('Скопировать команду');
    var failCopy = true;
    final clipboard = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        if (failCopy) throw PlatformException(code: 'clipboard');
        clipboard.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    client.state = 'running';
    client.notifyListeners();
    await tester.tap(find.text('Как обновить службу'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Сначала отключите VPN'), findsOneWidget);
    expect(copy, findsNothing);
    client.state = 'disconnected';
    client.notifyListeners();
    await tester.pumpAndSettle();
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.pumpAndSettle();
    final retry = find.text('Ошибка копирования. Повторить');
    expect(retry, findsOneWidget);
    failCopy = false;
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Команда скопирована.'),
      ),
      findsOneWidget,
    );
    expect(find.textContaining('После успешной установки'), findsOneWidget);
    expect(
      clipboard.single,
      contains('sudo ./scripts/install-linux-service.sh'),
    );
    expect(clipboard.single, isNot(contains('velum-service-control')));
    expect(client.serviceChecks, 2);
    client.supportsProcessRules = true;
    await tester.tap(find.text('Проверить службу'));
    await tester.pumpAndSettle();
    expect(client.serviceChecks, 3);
    expect(find.text(VelumClient.linuxServiceOwnerNotice), findsNothing);
    expect(find.textContaining('поддерживает правила для приложений'), findsOneWidget);
    expect(find.text('Команда скопирована.'), findsNothing);
    expect(find.text('Закрыть'), findsOneWidget);
    await tester.tap(find.text('Закрыть'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    client.dispose();
  }, skip: !Platform.isLinux);
}
