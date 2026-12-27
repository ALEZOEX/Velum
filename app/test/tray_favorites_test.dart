// ignore_for_file: implementation_imports, deprecated_member_use
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tray_manager/src/menu.dart' as tm;
import 'package:velum/client.dart';
import 'package:velum/tray_service.dart';

import 'tray_service_test.dart'
    show MockTrayManagerAdapter, MockWindowActionAdapter;

class _Client extends VelumClient {
  _Client(Directory directory, DaemonRequest request)
    : super(directory: directory, daemonRequest: request);

  final calls = <int>[];
  Future<void>? last;

  @override
  Future<void> activateProfile(int index) {
    calls.add(index);
    return last = super.activateProfile(index);
  }
}

const _one = Profile(
  'hy2://credential@192.0.2.1:443',
  'Берлин',
  id: 'private-one',
  favorite: true,
);
const _two = Profile(
  'hy2://credential@192.0.2.2:443',
  'Осло',
  id: 'private-two',
  favorite: true,
);

void main() {
  late Directory directory;
  late _Client client;
  late MockTrayManagerAdapter tray;
  late VelumTrayService service;
  final requests = <(String, Object?)>[];
  tm.MenuItem item(String key) => tray.currentMenu!.getMenuItem(key)!;
  void click(tm.MenuItem item) {
    // Match tray_manager's dispatch order, including both callback paths.
    item.onClick?.call(item);
    tray.listeners.single.onTrayMenuItemClick(item);
  }

  setUp(() {
    directory = Directory.systemTemp.createTempSync('velum-tray-favorites-');
    requests.clear();
    client =
        _Client(directory, (path, body) async {
            requests.add((path, body?['uri']));
            return {'state': 'running', 'activeProfile': _two.fingerprint};
          })
          ..state = 'disconnected'
          ..profiles.addAll([_one, _two]);
    tray = MockTrayManagerAdapter();
    service = VelumTrayService(
      client: client,
      trayAdapter: tray,
      windowAdapter: MockWindowActionAdapter(),
    );
  });

  tearDown(() async {
    service.dispose();
    await client.last;
    await client.shutdown();
    client.dispose();
    directory.deleteSync(recursive: true);
  });

  test('a stale cancellation must not start a new connection', () async {
    client.status = {'state': 'disconnected', 'connectionPending': true};
    await service.initialize();
    final old = item('toggle');
    expect(old.label, 'Отменить подключение');
    client.status = {'state': 'disconnected', 'connectionPending': false};
    click(old);
    await service.updateTray();
    expect(item('toggle').label, 'Подключиться');
    click(old);
    await Future<void>.delayed(Duration.zero);
    expect(requests, isEmpty);
    click(item('toggle'));
    click(item('toggle'));
    await Future<void>.delayed(Duration.zero);
    expect(requests.map((r) => r.$1), ['connect']);
  });

  test(
    'chooses once without connecting and refreshes the current name',
    () async {
      await service.initialize();
      expect(item('favorite-0').disabled, isTrue);
      final target = item('favorite-1');
      expect(target.label, 'Выбрать Осло');
      click(item('favorite-0'));
      click(target);
      click(target);
      expect(client.calls, [1]);
      await client.last;
      await service.updateTray();
      expect(client.selected, 1);
      expect(item('server').label, 'Сервер: Осло');
      expect(item('favorite-1').disabled, isTrue);
      expect(requests, isEmpty);
    },
  );

  test(
    'switches through the client once and never exposes a fingerprint',
    () async {
      client.state = 'running';
      client.status['activeProfile'] = _one.fingerprint;
      await service.initialize();
      expect(item('server').label, 'Сервер: Берлин');
      final target = item('favorite-1');
      expect(target.label, 'Переключиться на Осло');
      expect(requests, isEmpty);
      click(target);
      click(target);
      expect(client.calls, [1]);
      await client.last;
      await service.updateTray();
      expect(requests, [('connect', _two.uri)]);
      expect(item('server').label, 'Сервер: Осло');
      expect(item('favorite-1').disabled, isTrue);
      expect(
        tray.currentMenu!.toJson().toString(),
        isNot(contains(_two.fingerprint)),
      );
    },
  );

  test(
    'stale clicks cannot follow an edited URI, replaced list or new mode',
    () async {
      await service.initialize();
      final old = item('favorite-1');
      client.profiles[1] = _two.copyWith(uri: 'hy2://other@192.0.2.3:443');
      client.notifyListeners();
      click(old);
      await service.updateTray();
      final edited = item('favorite-1');
      expect(edited, isNot(same(old)));
      click(old);
      client.profiles[1] = _two.copyWith(
        id: 'another',
        subscriptionId: 'private-source',
      );
      client.notifyListeners();
      click(edited);
      await service.updateTray();
      click(edited);
      final select = item('favorite-1');
      client.state = 'running';
      click(select);
      await service.updateTray();
      click(select);
      expect(client.calls, isEmpty);
      expect(requests, isEmpty);
    },
  );

  test(
    'a removed active server does not mark its local fallback as connected',
    () async {
      client.state = 'running';
      client.status['activeProfile'] = _one.fingerprint;
      client.profiles.removeAt(0);
      await service.initialize();
      expect(item('server').label, 'Сервер: Другой профиль');
      expect(requests, isEmpty);
      click(item('favorite-0'));
      await client.last;
      expect(requests, [('connect', _two.uri)]);
    },
  );

  test('refreshes favorites, selection and labels without polling on traffic or latency', () async {
    await service.initialize();
    for (var i = 0; i < 10; i++) {
      client.status['uploadTotal'] = i;
      client.profiles[1] = _two.copyWith(latencyMs: i);
      client.notifyListeners();
    }
    await service.updateTray();
    expect(tray.setMenuCalls, 1);
    expect(tray.setIconCalls, 1);
    await client.rename(1, 'Норвегия');
    await service.updateTray();
    expect(item('favorite-1').label, 'Выбрать Норвегия');
    await client.toggleFavorite(1);
    await client.toggleFavorite(0);
    await service.updateTray();
    expect(tray.currentMenu!.getMenuItem('favorites'), isNull);
    expect(client.calls, isEmpty);
  });

  test(
    'bounds the list, distinguishes duplicate labels and hides secrets',
    () async {
      client.profiles
        ..clear()
        ..addAll([
          for (final (i, label) in [
            'hy2://credential@192.0.2.1:443',
            'PrivateKey = private-key',
            'example.test',
            'Осло',
            'Осло',
            'Лишний',
          ].indexed)
            _one.copyWith(
              id: 'private-$i',
              name: label,
              subscriptionId: 'private-source',
            ),
        ]);
      client.message = 'private-error';
      client.logs.add({'message': 'private-log'});
      await service.initialize();
      final serialized = tray.currentMenu!.toJson().toString();
      for (final secret in [
        'private',
        'PrivateKey',
        'hy2:',
        '192.0',
        'example.test',
        'credential',
        'Лишний',
      ]) {
        expect(serialized, isNot(contains(secret)));
      }
      expect(item('favorite-3').label, isNot(item('favorite-4').label));
      expect(tray.currentMenu!.getMenuItem('favorite-5'), isNull);
    },
  );

  test(
    'ignores a pending close, a busy client, and delayed events after dispose',
    () async {
      client.state = 'running';
      await service.initialize();
      final target = item('favorite-1');
      final close = service.exitApplication();
      click(target);
      await close; // No confirmation delegate, so exit was cancelled.
      client.busy = true;
      click(target);
      await service.updateTray();
      expect(item('favorite-1').disabled, isTrue);
      client.busy = false;
      await service.updateTray();
      final pending = item('favorite-1');
      service.dispose();
      service.onTrayMenuItemClick(pending);
      expect(client.calls, isEmpty);
      expect(requests, isEmpty);
    },
  );
}
