// ignore_for_file: implementation_imports, deprecated_member_use
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tray_manager/src/menu.dart' as tm;
import 'package:velum/client.dart';
import 'package:velum/tray_service.dart';

import 'tray_service_test.dart'
    show MockTrayManagerAdapter, MockWindowActionAdapter;

class _RetryTray extends MockTrayManagerAdapter {
  bool failNext = false;

  @override
  Future<void> setContextMenu(tm.Menu menu) async {
    if (failNext) {
      failNext = false;
      throw StateError('Panel temporarily unavailable');
    }
    await super.setContextMenu(menu);
  }
}

class _TrayClient extends VelumClient {
  _TrayClient() : super(directory: Directory('unused-tray-test'));

  int toggles = 0;

  @override
  Future<void> toggle() async {
    toggles++;
  }
}

void main() {
  test('reinitialization restores the menu and hides the login', () async {
    final client = _TrayClient()
      ..profiles.add(
        const Profile('hy2://sunset@192.0.2.1:443', 'EU sunset', favorite: true),
      );
    final tray = _RetryTray()..failNext = true;
    final service = VelumTrayService(
      client: client,
      trayAdapter: tray,
      windowAdapter: MockWindowActionAdapter(),
    );
    addTearDown(client.dispose);
    addTearDown(service.dispose);

    await service.initialize();
    expect(tray.currentMenu, isNull);
    await service.initialize();
    expect(tray.listeners, [service]);
    expect(tray.currentMenu!.toJson().toString(), isNot(contains('sunset')));
  });

  test('tray retries a failed menu binding without a state change', () async {
    final client = _TrayClient()
      ..state = 'disconnected'
      ..profiles.add(
        const Profile('hy2://fake@192.0.2.1:443', 'Alpha', id: 'a'),
      );
    final tray = _RetryTray();
    final service = VelumTrayService(
      client: client,
      trayAdapter: tray,
      windowAdapter: MockWindowActionAdapter(),
    );
    addTearDown(client.dispose);
    addTearDown(service.dispose);

    await service.initialize();
    final stale = tray.currentMenu!.getMenuItem('toggle')!;
    expect(stale.label, 'Подключиться');

    client.state = 'running';
    tray.failNext = true;
    await service.updateTray();
    expect(tray.failNext, isFalse);
    tray.listeners.single.onTrayMenuItemClick(stale);
    expect(client.toggles, 0);

    await service.updateTray();
    final current = tray.currentMenu!.getMenuItem('toggle')!;
    expect(current.label, 'Отключиться');
    tray.listeners.single.onTrayMenuItemClick(stale);
    expect(client.toggles, 0);
    tray.listeners.single.onTrayMenuItemClick(current);
    expect(client.toggles, 1);
  });
}
