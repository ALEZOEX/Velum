// ignore_for_file: implementation_imports, deprecated_member_use
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:tray_manager/src/menu.dart' as tm;
import 'package:tray_manager/src/tray_listener.dart' as tm;
import 'package:tray_manager/src/tray_manager.dart' as tm;

import 'client.dart';
import 'profile_title.dart';

/// Abstract interface for Tray Manager operations to enable deterministic unit testing.
abstract class TrayManagerAdapter {
  bool get isSupported;
  Future<bool> isAvailable();
  Future<void> destroy();
  Future<void> setIcon(String iconPath);
  Future<void> setToolTip(String toolTip);
  Future<void> setContextMenu(tm.Menu menu);
  void addListener(tm.TrayListener listener);
  void removeListener(tm.TrayListener listener);
}

/// Default adapter delegating to the real [tm.TrayManager.instance].
class RealTrayManagerAdapter implements TrayManagerAdapter {
  const RealTrayManagerAdapter();

  @override
  bool get isSupported {
    try {
      return tm.TrayManager.instance.isSupported;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> isAvailable() async {
    if (!isSupported) return false;
    if (Platform.isLinux) {
      for (final service in [
        'org.kde.StatusNotifierWatcher',
        'com.canonical.StatusNotifierWatcher',
      ]) {
        try {
          final result = await Process.run('gdbus', [
            'call',
            '--session',
            '--timeout',
            '1',
            '--dest',
            service,
            '--object-path',
            '/StatusNotifierWatcher',
            '--method',
            'org.freedesktop.DBus.Properties.Get',
            service,
            'IsStatusNotifierHostRegistered',
          ]);
          if (result.exitCode != 0 ||
              !RegExp(r'\btrue\b').hasMatch(result.stdout.toString())) {
            continue;
          }
          final registered = await Process.run('gdbus', [
            'call',
            '--session',
            '--timeout',
            '1',
            '--dest',
            service,
            '--object-path',
            '/StatusNotifierWatcher',
            '--method',
            'org.freedesktop.DBus.Properties.Get',
            service,
            'RegisteredStatusNotifierItems',
          ]);
          if (registered.exitCode == 0 &&
              registered.stdout.toString().contains(
                'org.kde.StatusNotifierItem-$pid-',
              )) {
            return true;
          }
        } catch (_) {}
      }
      return false;
    }
    if (Platform.isWindows) {
      try {
        return tm.TrayManager.instance.trayIcon?.isVisible() ?? false;
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  @override
  Future<void> destroy() => tm.TrayManager.instance.destroy();

  @override
  Future<void> setIcon(String iconPath) =>
      tm.TrayManager.instance.setIcon(iconPath);

  @override
  Future<void> setToolTip(String toolTip) =>
      tm.TrayManager.instance.setToolTip(toolTip);

  @override
  Future<void> setContextMenu(tm.Menu menu) =>
      tm.TrayManager.instance.setContextMenu(menu);

  @override
  void addListener(tm.TrayListener listener) =>
      tm.TrayManager.instance.addListener(listener);

  @override
  void removeListener(tm.TrayListener listener) =>
      tm.TrayManager.instance.removeListener(listener);
}

/// Abstract interface for native window operations (hide, show, close, isVisible).
abstract class WindowActionAdapter {
  Future<void> show();
  Future<void> hide();
  Future<void> close();
  Future<bool> isVisible();
  void setCloseRequestHandler(Future<void> Function()? handler);
}

/// Platform channel adapter using the "velum/window" channel.
class MethodChannelWindowAdapter implements WindowActionAdapter {
  const MethodChannelWindowAdapter();
  static const _channel = MethodChannel('velum/window');

  @override
  Future<void> show() => _channel.invokeMethod<void>('show');
  @override
  Future<void> hide() => _channel.invokeMethod<void>('hide');
  @override
  Future<void> close() async {
    try {
      await _channel.invokeMethod<void>('closeConfirmed');
    } on PlatformException catch (error) {
      if (error.code != 'window') rethrow; // Already destroyed is idempotent.
    }
  }

  @override
  Future<bool> isVisible() async =>
      await _channel.invokeMethod<bool>('isVisible') ?? false;
  @override
  void setCloseRequestHandler(Future<void> Function()? handler) {
    _channel.setMethodCallHandler(
      handler == null
          ? null
          : (call) async {
              if (call.method != 'closeRequested') {
                throw MissingPluginException();
              }
              await handler();
            },
    );
  }
}

enum ExitFailureAction { retry, cancel, force }

abstract class ExitInteraction {
  Future<bool> confirmProtectionLoss();
  Future<ExitFailureAction> cleanupFailed(Object error);
}

// Compare what the menu represents, ignoring latency and lastChecked updates.
// Keep profile identity inside Dart. Native menu keys are only visible slots.
typedef _TrayProfile = ({
  int index,
  String id,
  String? subscriptionId,
  String uri,
  String name,
});

typedef _TrayState = ({
  String state,
  bool verified,
  String active,
  int count,
  _TrayProfile? selected,
  bool selectionLocked,
  bool busy,
});

/// Service managing the system tray icon, context menu, and application lifecycle.
class VelumTrayService with tm.TrayListener {
  VelumTrayService({
    required this.client,
    this.trayAdapter = const RealTrayManagerAdapter(),
    this.windowAdapter = const MethodChannelWindowAdapter(),
    this.exitInteraction,
    bool? watchTray,
    this.trayPollInterval = const Duration(seconds: 1),
    this.scheduleTrayCheck = Timer.new,
  }) : watchTray = watchTray ?? Platform.isLinux;

  final VelumClient client;
  final TrayManagerAdapter trayAdapter;
  final WindowActionAdapter windowAdapter;
  final bool watchTray;
  final Duration trayPollInterval;
  final Timer Function(Duration, void Function()) scheduleTrayCheck;
  ExitInteraction? exitInteraction;
  Future<void>? _closeRequest;
  Future<void>? _trayDestruction;
  Future<void> _trayWork = Future<void>.value();
  Future<void> _windowWork = Future<void>.value();
  Future<bool>? _hideRequest;
  Future<void>? _trayCheck;
  Timer? _trayTimer;
  bool _hiddenForTray = false;
  int _windowRevision = 0;
  bool _exitRequested = false;
  bool _exiting = false;
  bool _closed = false;

  bool _initialized = false;
  bool _disposed = false;
  bool _traySupported = false;
  bool _trayRegistered = false;

  bool get isSupported => _traySupported;

  static const _favoriteLimit = 5;
  final _favoriteActions = <tm.MenuItem, int>{};
  tm.MenuItem? _toggleAction;
  bool _choosing = false;
  _TrayState? _cachedState;
  List<_TrayProfile> _cachedFavorites = const [];

  _TrayProfile _profile(int index) {
    final p = client.profiles[index];
    return (
      index: index,
      id: p.id,
      subscriptionId: p.subscriptionId,
      uri: p.uri,
      name: safeProfileTitle(p),
    );
  }

  _TrayProfile? get _selected =>
      client.selected >= 0 && client.selected < client.profiles.length
      ? _profile(client.selected)
      : null;

  List<_TrayProfile> get _favorites => client.profiles.indexed
      .where((entry) => entry.$2.favorite)
      .take(_favoriteLimit)
      .map((entry) => _profile(entry.$1))
      .toList();

  _TrayState get _state => (
    state: client.pendingDesktopConnection ? 'pending' : client.state,
    verified: client.verified,
    active: client.activeProfile,
    count: client.profiles.length,
    selected: _selected,
    selectionLocked: client.profileSelectionLocked,
    busy: client.busy,
  );

  bool get _menuCurrent =>
      _state == _cachedState && listEquals(_favorites, _cachedFavorites);

  /// Initializes the tray icon, listeners, and window close-interception settings.
  Future<void> initialize() async {
    if (_disposed || _closed || _exiting) return;
    if (_initialized && _trayRegistered) return updateTray();
    if (!_initialized) {
      windowAdapter.setCloseRequestHandler(handleWindowClose);
      client.addListener(_onClientChanged);
      _initialized = true;
    }
    try {
      _traySupported = trayAdapter.isSupported;
    } catch (_) {
      _traySupported = false;
    }
    if (!_traySupported) return;
    try {
      trayAdapter.addListener(this);
      _trayRegistered = true;
    } catch (_) {
      _traySupported = false;
      return;
    }
    await updateTray(force: true);
  }

  void _onClientChanged() {
    if (_disposed || !_initialized || _exiting || _closed) return;

    if (_traySupported && !_menuCurrent) unawaited(updateTray());
  }

  /// Refreshes the tray icon and context menu.
  Future<void> updateTray({bool force = false}) {
    if (_exiting || _closed || _disposed) return _trayWork;
    _trayWork = _trayWork.then((_) => _updateTray(force: force));
    return _trayWork;
  }

  Future<void> _updateTray({bool force = false}) async {
    if (!_traySupported || _disposed || _exiting || _closed) return;

    if (!force && _menuCurrent) return;

    final currentState = client.state;
    final state = _state;
    final favorites = _favorites;
    _cachedState = null;
    // Invalidate clicks from a previous native menu before any async work.
    _favoriteActions.clear();
    _toggleAction = null;
    final menu = _buildMenu(favorites);

    // 1. Set Status Icon
    final iconPath = _iconForState(currentState);
    try {
      await trayAdapter.setIcon(iconPath);
      await trayAdapter.setToolTip('Velum — ${_statusLabel(currentState)}');
    } catch (_) {
      if (_hiddenForTray) await _showBestEffort();
      return;
    }
    if (_exiting || _closed || _disposed) return;

    // 2. Bind only the exact menu items passed to the native adapter.
    try {
      await trayAdapter.setContextMenu(menu);
      if (_exiting || _closed || _disposed) return;
      _toggleAction = menu.getMenuItem('toggle');
      for (final (slot, profile) in favorites.indexed) {
        final item = menu.getMenuItem('favorite-$slot');
        if (item != null && !item.disabled) {
          _favoriteActions[item] = profile.index;
        }
      }
      _cachedFavorites = favorites;
      _cachedState = state;
    } catch (_) {
      if (_hiddenForTray) await _showBestEffort();
    }
  }

  String _iconForState(String state) {
    switch (state) {
      case 'running':
        return 'assets/tray/tray_running.png';
      case 'connecting':
      case 'reconnecting':
        return 'assets/tray/tray_connecting.png';
      case 'error':
      case 'failed':
        return 'assets/tray/tray_error.png';
      case 'disconnected':
      case 'offline':
      default:
        return 'assets/tray/tray_disconnected.png';
    }
  }

  String _statusLabel(String state) {
    if (client.pendingDesktopConnection) return 'Есть запрос подключения';
    switch (state) {
      case 'running':
        return client.verified ? 'Соединение проверено' : 'Ядро запущено';
      case 'connecting':
        return 'Подключение...';
      case 'reconnecting':
        return 'Переподключение...';
      case 'error':
      case 'failed':
        return 'Ошибка';
      case 'disconnected':
        return 'Отключено';
      case 'offline':
        return 'Служба офлайн';
      case 'disconnecting':
        return 'Отключение...';
      default:
        return 'Неизвестно';
    }
  }

  // Profile names can come from untrusted subscriptions or imported links.
  static final _unsafeLabel = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069@:/\\?%=&]'
    r'|[a-f0-9]{16}|[a-z0-9_+-]{24}|[a-z0-9-]\.[a-z0-9-]',
    caseSensitive: false,
  );

  String _safeLabel(String name, String fallback) {
    final text = name.trim();
    if (text.isEmpty || _unsafeLabel.hasMatch(text)) return fallback;
    if (text.length <= 40) return text;
    return '${String.fromCharCodes(text.runes.take(40))}…';
  }

  String _profileLabel(_TrayProfile profile) =>
      _safeLabel(profile.name, 'Профиль №${profile.index + 1}');

  bool get _canChoose =>
      !client.profileSelectionLocked &&
      !client.connecting &&
      !client.disconnecting &&
      _selected != null;

  /// Builds the context menu representation from the current client state.
  tm.Menu buildMenu() => _buildMenu(_favorites);

  tm.Menu _buildMenu(List<_TrayProfile> favorites) {
    final running = client.running;
    final selected = _selected;
    final hasProfiles = selected != null;
    final active = running || client.connecting ? client.activeProfile : '';
    bool current(_TrayProfile profile) => active.isEmpty
        ? profile.index == client.selected
        : client.profiles[profile.index].fingerprint == active;
    final shown = selected != null && current(selected)
        ? selected
        : favorites.where(current).firstOrNull;
    final activeServerName = shown != null
        ? _profileLabel(shown)
        : active.isEmpty
        ? 'Не выбран'
        : client.profiles.isEmpty
        ? _safeLabel(active, 'Другой профиль')
        : 'Другой профиль';
    final names = favorites.map(_profileLabel).toList();
    final action = running ? 'Переключиться на' : 'Выбрать';
    String favoriteLabel(int slot) {
      final profile = favorites[slot];
      final name = names[slot];
      final duplicate = names.indexOf(name) != names.lastIndexOf(name);
      final suffix = duplicate ? ' №${profile.index + 1}' : '';
      final verb = profile == shown ? 'Выбран' : action;
      return '$verb $name$suffix';
    }

    final toggleLabel = running || client.connecting
        ? 'Отключиться'
        : client.pendingDesktopConnection
        ? 'Отменить подключение'
        : 'Подключиться';

    return tm.Menu(
      items: [
        tm.MenuItem(key: 'open', label: 'Открыть Velum'),
        tm.MenuItem(
          key: 'toggle',
          label: toggleLabel,
          disabled:
              (!running &&
                  !client.connecting &&
                  !hasProfiles &&
                  !client.pendingDesktopConnection) ||
              client.state == 'offline' ||
              client.busy,
        ),
        tm.MenuItem.separator(),
        tm.MenuItem(
          key: 'server',
          label: 'Сервер: $activeServerName',
          disabled: true,
        ),
        tm.MenuItem(
          key: 'status',
          label: 'Статус: ${_statusLabel(client.state)}',
          disabled: true,
        ),
        if (favorites.isNotEmpty) ...[
          tm.MenuItem.separator(),
          tm.MenuItem(key: 'favorites', label: 'Избранное', disabled: true),
          for (final (slot, profile) in favorites.indexed)
            tm.MenuItem(
              key: 'favorite-$slot',
              label: favoriteLabel(slot),
              disabled: !_canChoose || profile == shown,
            ),
        ],
        tm.MenuItem.separator(),
        tm.MenuItem(key: 'exit', label: 'Выход'),
      ],
    );
  }

  // --- TrayListener Callbacks ---

  @override
  void onTrayIconMouseDown() {
    unawaited(_showBestEffort());
  }

  @override
  void onTrayIconRightMouseDown() {
    // On Windows, right click triggers popup context menu automatically or via native API
  }

  @override
  void onTrayMenuItemClick(tm.MenuItem menuItem) {
    if (_disposed || _exiting || _closed || menuItem.disabled) return;
    final index = _favoriteActions[menuItem];
    if (index != null) {
      if (_closeRequest == null && !_choosing && _canChoose && _menuCurrent) {
        unawaited(_runAction(() => client.activateProfile(index)));
      }
      return;
    }
    switch (menuItem.key) {
      case 'open':
        unawaited(_showBestEffort());
        break;
      case 'toggle':
        // A delayed press on “Cancel” must never start a connection after
        // the daemon finished cancelling it or a new menu replaced it.
        if (identical(menuItem, _toggleAction) &&
            _menuCurrent &&
            _closeRequest == null &&
            !client.busy &&
            !_choosing) {
          unawaited(_runAction(client.toggle));
        }
        break;
      case 'exit':
        unawaited(exitApplication());
        break;
    }
  }

  Future<void> _runAction(Future<void> Function() action) async {
    // The client queues its work before busy becomes visible to the UI.
    _choosing = true;
    try {
      await action();
    } catch (_) {
      // A concurrent removal or failed save must not escape the tray callback.
      if (!_disposed && !_exiting && !_closed) await _showBestEffort();
    } finally {
      _choosing = false;
    }
  }

  // --- Window and Lifecycle Actions ---

  /// Shows the main GUI window and brings it to the foreground.
  Future<void> showWindow() async {
    ++_windowRevision;
    _stopTrayWatch();
    try {
      await _windowAction(() async {
        if (!_closed) await windowAdapter.show();
        _hiddenForTray = false;
      });
    } catch (_) {
      // Keep recovery armed if the native show failed while still hidden.
      _scheduleTrayWatch();
      rethrow;
    }
  }

  /// Hides the main GUI window to the system tray.
  Future<void> hideWindow() async => await _hideToTray();

  Future<void> _windowAction(Future<void> Function() action) {
    final work = _windowWork.then((_) => action());
    _windowWork = work.catchError((Object _) {});
    return work;
  }

  Future<bool> _hideToTray() {
    return _hideRequest ??= _performHide().whenComplete(() {
      _hideRequest = null;
    });
  }

  Future<bool> _performHide() async {
    if (_disposed || _exiting || _closed) return false;
    final revision = ++_windowRevision;
    _stopTrayWatch();
    final available = await _canHide();
    if (revision != _windowRevision || _disposed || _exiting || _closed) {
      return true; // A newer show/exit superseded this request.
    }
    if (!available) {
      final wasHidden = _hiddenForTray;
      if (wasHidden) await _showBestEffort();
      return wasHidden;
    }
    try {
      await _windowAction(() async {
        if (revision == _windowRevision &&
            !_disposed &&
            !_exiting &&
            !_closed) {
          _hiddenForTray = true;
          await windowAdapter.hide();
        }
      });
      if (revision == _windowRevision && !_disposed && !_exiting && !_closed) {
        // Close the check/hide race before returning to the close controller.
        if (watchTray) {
          final previous = _trayCheck;
          if (previous != null) await previous;
          if (revision == _windowRevision &&
              !_disposed &&
              !_exiting &&
              !_closed) {
            await _checkHiddenTray();
          }
        }
        _scheduleTrayWatch();
      }
    } catch (_) {
      await _showBestEffort();
    }
    return true;
  }

  void _stopTrayWatch() {
    _trayTimer?.cancel();
    _trayTimer = null;
  }

  void _scheduleTrayWatch() {
    if (!watchTray ||
        !_hiddenForTray ||
        _disposed ||
        _exiting ||
        _closed ||
        _trayTimer != null ||
        _trayCheck != null) {
      return;
    }
    _trayTimer = scheduleTrayCheck(trayPollInterval, () {
      _trayTimer = null;
      unawaited(_checkHiddenTray());
    });
  }

  Future<void> _checkHiddenTray() {
    if (_trayCheck != null) return _trayCheck!;
    final revision = _windowRevision;
    final work = () async {
      if (!_hiddenForTray || _disposed || _exiting || _closed) return;
      bool available;
      try {
        if (await windowAdapter.isVisible()) {
          if (revision == _windowRevision) _hiddenForTray = false;
          return;
        }
        available = await trayAdapter.isAvailable();
      } catch (_) {
        available = false;
      }
      if (revision != _windowRevision || _disposed || _exiting || _closed) {
        return;
      }
      if (!available) await _showBestEffort();
    }();
    _trayCheck = work.whenComplete(() {
      _trayCheck = null;
      _scheduleTrayWatch();
    });
    return _trayCheck!;
  }

  Future<bool> _canHide() async {
    if (!_initialized ||
        !_traySupported ||
        _trayDestruction != null ||
        _disposed ||
        _exiting ||
        _closed) {
      return false;
    }
    try {
      await _trayWork;
      if (!watchTray && _cachedState == null) await updateTray();
      if (_cachedState != null && await trayAdapter.isAvailable()) return true;
      if (!watchTray) return false;
      // A failed setup may leave a partially registered Linux item.
      // cnativeapi registers once at creation, not when a watcher reappears.
      // Retry only on a user hide request, serialized with menu updates/exit.
      final work = _trayWork.then((_) async {
        if (_disposed || _exiting || _closed || _trayDestruction != null) {
          return;
        }
        await trayAdapter.destroy();
        await _updateTray(force: true);
      });
      _trayWork = work.catchError((Object _) {});
      await work;
      return _cachedState != null &&
          !_disposed &&
          !_exiting &&
          !_closed &&
          _trayDestruction == null &&
          await trayAdapter.isAvailable();
    } catch (_) {
      return false;
    }
  }

  Future<void> handleWindowClose() => _requestClose(exit: false);
  Future<void> exitApplication() => _requestClose(exit: true);

  Future<void> _requestClose({required bool exit}) {
    if (_disposed || _closed) return Future<void>.value();
    if (exit) _exitRequested = true;
    return _closeRequest ??= _processClose().whenComplete(() {
      _closeRequest = null;
      _exitRequested = false;
    });
  }

  Future<void> _showBestEffort() async {
    try {
      await showWindow();
    } catch (_) {}
  }

  Future<void> _processClose() async {
    if (!_exitRequested &&
        client.settings['minimizeToTray'] == true &&
        await _hideToTray()) {
      if (!_exitRequested || _disposed) return;
    }
    await _showBestEffort();
    if (_disposed) return;
    final interaction = exitInteraction;
    // No ready UI delegate means no implicit consent to lose protection.
    if (client.protectionMayBeActive &&
        (interaction == null || !await interaction.confirmProtectionLoss())) {
      return;
    }
    if (_disposed) return;
    _exiting = true;
    _stopTrayWatch();
    var retry = false;
    var force = false;
    while (!_disposed) {
      try {
        if (!force) await client.prepareForExit(retry: retry);
        await client.finishExit(force: force);
        try {
          await _destroyTrayOnce();
        } catch (_) {
          if (!force) rethrow;
        }
        await _windowAction(windowAdapter.close);
        _closed = true;
        windowAdapter.setCloseRequestHandler(null);
        return;
      } catch (error) {
        if (_disposed) return;
        await _showBestEffort();
        final decision = interaction == null
            ? ExitFailureAction.cancel
            : await interaction.cleanupFailed(error);
        if (decision == ExitFailureAction.cancel) {
          await client.cancelExit();
          _exiting = false;
          if (_trayDestruction != null) _traySupported = false;
          await updateTray(force: true);
          return;
        }
        force = decision == ExitFailureAction.force;
        retry = decision == ExitFailureAction.retry;
      }
    }
  }

  Future<void> _destroyTrayOnce() => _trayDestruction ??= () async {
    await _trayWork;
    if (!_trayRegistered) return;
    try {
      await trayAdapter.destroy();
    } catch (_) {
      _trayDestruction = null;
      rethrow;
    }
  }();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    ++_windowRevision;
    _stopTrayWatch();
    // A pending native hide must finish before this final best-effort reveal.
    if (_hiddenForTray) unawaited(_showBestEffort());
    windowAdapter.setCloseRequestHandler(null);
    client.removeListener(_onClientChanged);
    if (_trayRegistered) trayAdapter.removeListener(this);
    unawaited(_destroyTrayOnce().catchError((Object _) {}));
  }
}
