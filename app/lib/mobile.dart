import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';

import 'android_updates.dart';
import 'android_vpn.dart';
import 'arena_icons.dart';
import 'arena_import.dart';
import 'arena_orb.dart';
import 'arena_style.dart';
import 'client.dart';
import 'mobile_actions.dart';
import 'mobile_favorites.dart';
import 'mobile_home_servers.dart';
import 'mobile_import_shortcuts.dart';
import 'mobile_latency.dart';
import 'mobile_source_commands.dart';
import 'mobile_profile_info.dart';
import 'mobile_quick_actions.dart';
import 'mobile_recent_servers.dart';
import 'mobile_servers.dart';
import 'mobile_settings.dart';
import 'mobile_routing.dart';
import 'mobile_traffic.dart';
import 'mobile_updates.dart';

/// The activity can be recreated while Android continues to own the VPN.
class MobileApp extends StatelessWidget {
  const MobileApp({super.key, this.client});

  /// An already initialized client, when provided, is owned by the caller.
  final VelumClient? client;

  @override
  Widget build(BuildContext context) =>
      _MobileSession(key: ObjectKey(client), client: client);
}

// Changing clients also releases lifecycle callbacks and pending startup work.
class _MobileSession extends StatefulWidget {
  const _MobileSession({super.key, required this.client});
  final VelumClient? client;

  @override
  State<_MobileSession> createState() => _MobileSessionState();
}

class _MobileSessionState extends State<_MobileSession> {
  late final AppLifecycleListener lifecycle;
  VelumClient? client;
  late String themeId;
  late ThemeMode themeMode;
  bool failed = false;
  VelumClient? initializing;

  bool get hidden => switch (WidgetsBinding.instance.lifecycleState) {
    AppLifecycleState.hidden || AppLifecycleState.paused => true,
    _ => false,
  };

  void lifecycleChanged(AppLifecycleState state) {
    final current = client ?? initializing;
    if (state == AppLifecycleState.resumed) {
      current?.pauseAndroidStatusPolling(false);
      client?.refresh();
    } else if (hidden) {
      current?.pauseAndroidStatusPolling(true);
    }
  }

  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(onStateChange: lifecycleChanged);
    final supplied = widget.client;
    if (supplied == null) {
      unawaited(start());
    } else {
      supplied.pauseAndroidStatusPolling(hidden);
      attach(supplied);
    }
  }

  void attach(VelumClient current) {
    client = current;
    themeId = current.settings['themeId'] as String;
    themeMode = arenaThemeMode(current.settings['theme']);
    current.addListener(updateTheme);
  }

  // Status arrives every three seconds. Only the active page and backdrop
  // need those updates, not MaterialApp or its generated color scheme.
  void updateTheme() {
    final next = client!.settings['themeId'] as String;
    final mode = arenaThemeMode(client!.settings['theme']);
    if (next == themeId && mode == themeMode) return;
    setState(() {
      themeId = next;
      themeMode = mode;
    });
  }

  Future<void> start() async {
    if (failed) setState(() => failed = false);
    try {
      final pending = await createAndroidClient();
      if (!mounted) {
        pending.dispose();
        return;
      }
      initializing = pending;
      pending.pauseAndroidStatusPolling(hidden);
      await pending.initialize();
      if (!mounted) return;
      initializing = null;
      setState(() => attach(pending));
    } catch (_) {
      if (!mounted) return;
      initializing?.dispose();
      initializing = null;
      setState(() => failed = true);
    }
  }

  @override
  void dispose() {
    lifecycle.dispose();
    client?.removeListener(updateTheme);
    initializing?.dispose();
    if (widget.client == null) {
      client?.dispose();
    } else {
      client?.pauseAndroidStatusPolling(false);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current = client;
    if (current == null) {
      return MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: arenaTheme(Brightness.dark),
        home: Scaffold(
          body: SafeArea(
            child: Center(
              child: failed
                  ? FilledButton(
                      onPressed: start,
                      child: const Text('Не удалось открыть Velum. Повторить'),
                    )
                  : const CircularProgressIndicator(),
            ),
          ),
        ),
      );
    }
    return MaterialApp(
      title: 'Velum',
      debugShowCheckedModeBanner: false,
      theme: arenaTheme(Brightness.light, themeId: themeId),
      darkTheme: arenaTheme(Brightness.dark, themeId: themeId),
      themeMode: themeMode,
      home: _Home(client: current),
    );
  }
}

class _Home extends StatefulWidget {
  const _Home({required this.client});
  final VelumClient client;

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  static const tabs = [
    ('Power', 'VPN'),
    ('Server', 'Серверы'),
    ('Layers', 'Подписки'),
    ('Settings', 'Настройки'),
  ];

  int page = 0;
  late final MobileRecentServers recent;
  _ImportReceipt? _receipt;
  final homeFeed = ScrollController(keepScrollOffset: false);
  PageStorageBucket serverView = PageStorageBucket();
  String? serverSource;
  VelumClient get client => widget.client;
  AndroidUpdates? updates;
  AppLifecycleListener? updateLifecycle;

  @override
  void initState() {
    super.initState();
    recent = MobileRecentServers(client);
    if (!client.androidVpn || !Platform.isAndroid) return;
    final owner = updates = AndroidUpdates(onOffer: _offerUpdate);
    updateLifecycle = AppLifecycleListener(
      onResume: () => unawaited(owner.resume()),
      onHide: owner.pause,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(owner.resume());
      }
    });
  }

  void _offerUpdate() {
    if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
    final owner = updates!;
    final release = owner.newer ?? owner.release!;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(
          owner.ready && owner.newer == null
              ? 'Velum ${release.version} готов к установке'
              : 'Доступен Velum ${release.version}',
        ),
        action: SnackBarAction(
          label: 'Открыть',
          onPressed: () {
            if (mounted && ModalRoute.isCurrentOf(context) == true) {
              showAndroidUpdates(context, client, owner);
            }
          },
        ),
      ),
    );
  }

  @override
  void dispose() {
    recent.dispose();
    homeFeed.dispose();
    updateLifecycle?.dispose();
    updates?.dispose();
    super.dispose();
  }

  // Keep the result in the page layout. Reading the accessibility tree or
  // updating the list must not detach the retry button from its explanation.
  VoidCallback showReceipt(Widget body, Duration duration) {
    if (!mounted) return () {};
    void close() {
      if (mounted && identical(_receipt?.body, body)) dismissReceipt();
    }

    setState(() {
      _receipt = _ImportReceipt(
        key: ObjectKey(body),
        body: body,
        duration: duration,
        onClose: close,
      );
    });
    return close;
  }

  void dismissReceipt() {
    if (_receipt != null) setState(() => _receipt = null);
  }

  void goTo(int index) {
    dismissReceipt();
    FocusScope.of(context).unfocus();
    if (page == 0 && index == 0 && homeFeed.hasClients) {
      homeFeed.jumpTo(0);
      return;
    }
    setState(() => page = index);
  }

  // An explicit count on Home promises a particular list. A normal tab
  // switch should still restore the user's search, filters and scroll.
  void openServers([String? sourceId]) {
    serverView = PageStorageBucket();
    serverSource = sourceId;
    goTo(1);
  }

  bool _importOpen = false;

  Future<void> openImport({bool paste = false, bool camera = false}) async {
    if (_importOpen || ModalRoute.isCurrentOf(context) != true) return;
    dismissReceipt();
    _importOpen = true;
    try {
      await _showImport(paste: paste, camera: camera);
    } finally {
      _importOpen = false;
    }
  }

  Future<void> _showImport({required bool paste, required bool camera}) async {
    final ready = await showArenaImport(
      context,
      client,
      paste: paste,
      camera: camera,
      onReceipt: showReceipt,
      onOpenSource: (id) {
        if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
        if (!client.subscriptions.any((s) => s.id == id)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Подписка уже удалена.')),
          );
          return;
        }
        openServers(id);
      },
    );
    if (mounted && ready == true) goTo(0);
  }

  Widget importShortcuts() => MobileImportShortcuts(
    onAdd: openImport,
    onPaste: () => openImport(paste: true),
    onCamera: () => openImport(camera: true),
  );

  Widget header(ColorScheme palette) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 6, 12, 8),
    child: Row(
      children: [
        Expanded(
          child: Text(
            page == 0 ? 'VELUM' : tabs[page].$2,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: page == 0 ? palette.primary : palette.onSurface,
              fontSize: 20,
              letterSpacing: page == 0 ? 1.4 : 0,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        if (page == 0)
          IconButton(
            tooltip: 'Открыть настройки VPN',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => goTo(3),
          ),
        IconButton(
          tooltip: 'Журнал VPN',
          icon: const ArenaGlyph('Terminal', size: 22),
          onPressed: () => showMobileLogs(context, client),
        ),
        if (page == 0)
          IconButton(
            tooltip: 'Добавить сервер или подписку',
            icon: ArenaGlyph('Plus', size: 26, color: palette.primary),
            onPressed: openImport,
          )
        else
          IconButton.filled(
            tooltip: 'Добавить сервер или подписку',
            icon: ArenaGlyph('Plus', size: 22, color: palette.onPrimary),
            onPressed: openImport,
          ),
      ],
    ),
  );

  Widget navigation(ColorScheme palette) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tabWidth = constraints.maxWidth / tabs.length;
          final compact =
              tabWidth < MediaQuery.textScalerOf(context).scale(12) * 6;
          return ClipRRect(
            borderRadius: BorderRadius.circular(30),
            child: NavigationBar(
              height: compact ? 60 : 72,
              backgroundColor: palette.surfaceContainerLow,
              indicatorColor: palette.primary.withValues(alpha: .18),
              selectedIndex: page,
              onDestinationSelected: goTo,
              labelBehavior: compact
                  ? NavigationDestinationLabelBehavior.alwaysHide
                  : NavigationDestinationLabelBehavior.alwaysShow,
              destinations: [
                for (final (glyph, name) in tabs)
                  NavigationDestination(
                    icon: ArenaGlyph(
                      glyph,
                      size: 21,
                      color: palette.onSurfaceVariant,
                    ),
                    selectedIcon: ArenaGlyph(
                      glyph,
                      size: 21,
                      color: palette.primary,
                    ),
                    label: name,
                  ),
              ],
            ),
          );
        },
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final palette = Theme.of(context).colorScheme;
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    final body = ListenableBuilder(
      listenable: client,
      builder: (_, _) => switch (page) {
        1 => PageStorage(
          // A shortcut can be used from an already filtered Servers tab.
          // Recreate its state only when opening a specific list explicitly.
          key: ObjectKey(serverView),
          bucket: serverView,
          child: MobileServers(
            client: client,
            emptyActions: importShortcuts(),
            initialTabSourceId: serverSource,
            onSelected: () => goTo(0),
            onImport: openImport,
          ),
        ),
        2 => MobileSubscriptions(
          client: client,
          emptyActions: importShortcuts(),
          onImport: openImport,
          onSelected: () => goTo(0),
        ),
        3 => MobileSettings(
          client: client,
          updates: updates,
          onSubscriptions: () => goTo(2),
        ),
        _ => _Connection(
          client: client,
          recent: recent,
          emptyActions: importShortcuts(),
          feed: homeFeed,
          onServers: openServers,
          onImport: openImport,
        ),
      },
    );
    return PopScope(
      canPop: page == 0,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) goTo(0);
      },
      child: Scaffold(
        // Keep the backdrop behind the rounded bar. Let Scaffold reserve its
        // real height so a save notice cannot intercept taps on the tabs.
        extendBody: true,
        bottomNavigationBar: typing
            ? null
            : SafeArea(
                top: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ?_receipt,
                    Center(heightFactor: 1, child: navigation(palette)),
                  ],
                ),
              ),
        body: Stack(
          children: [
            Positioned.fill(
              child: RepaintBoundary(
                child: ListenableBuilder(
                  listenable: client,
                  builder: (_, _) => ArenaBackdrop(
                    patternId: client.settings['patternId'] as String,
                    intensity: client.settings['patternIntensity'] as int,
                    connected: client.running,
                  ),
                ),
              ),
            ),
            SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: page == 0 || page == 3 ? 900 : 720,
                  ),
                  child: Column(
                    children: [
                      if (!typing) header(palette),
                      // Keep the search field mounted as the keyboard replaces
                      // the header and navigation in compact windows.
                      Expanded(
                        key: const ValueKey('mobile-content'),
                        child: body,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ImportReceipt extends StatefulWidget {
  const _ImportReceipt({
    super.key,
    required this.body,
    required this.duration,
    required this.onClose,
  });

  final Widget body;
  final Duration duration;
  final VoidCallback onClose;

  @override
  State<_ImportReceipt> createState() => _ImportReceiptState();
}

class _ImportReceiptState extends State<_ImportReceipt>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _current = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _current = ModalRoute.isCurrentOf(context) == true;
    _scheduleDismissal();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _scheduleDismissal();
  }

  // The keyboard removes this widget. A routing dialog or a trip to
  // Android settings can cover it without unmounting it. Give the user
  // the full reading time once the actions are visible again.
  void _scheduleDismissal() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (!_current || (state != null && state != AppLifecycleState.resumed)) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= Timer(widget.duration, widget.onClose);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final height = MediaQuery.sizeOf(context).height;
    return Semantics(
      key: const ValueKey('mobile-import-receipt'),
      container: true,
      liveRegion: true,
      onDismiss: widget.onClose,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 480, maxHeight: height * .35),
          child: Material(
            color: theme.colorScheme.surfaceContainerHigh,
            textStyle: theme.textTheme.bodyMedium,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(color: theme.colorScheme.outlineVariant),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: widget.body),
                  IconButton(
                    tooltip: 'Скрыть результат импорта',
                    style: IconButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Connection extends StatefulWidget {
  const _Connection({
    required this.client,
    required this.recent,
    required this.emptyActions,
    required this.feed,
    required this.onServers,
    required this.onImport,
  });

  final VelumClient client;
  final MobileRecentServers recent;
  final Widget emptyActions;
  final ScrollController feed;
  final void Function([String? sourceId]) onServers;
  final VoidCallback onImport;

  @override
  State<_Connection> createState() => _ConnectionState();
}

class _ConnectionState extends State<_Connection> {
  VelumClient get client => widget.client;
  Timer? _doubleTap;
  bool _feedMoved = false;

  Future<void> manageSource(String id) async {
    if (!client.subscriptions.any((s) => s.id == id)) return;
    final result = await openMobileSubscription(context, client, id);
    if (!mounted || result == null) return;
    if (result) {
      showSelection();
    } else {
      widget.onImport();
    }
  }

  void showSelection() {
    if (!widget.feed.hasClients || widget.feed.offset <= 0) return;
    // The second tap can land on a different control after the scroll jump.
    // Only shield the feed for the rest of the original double-tap window.
    if (_doubleTap != null) setState(() => _feedMoved = true);
    widget.feed.jumpTo(0);
  }

  void guardDoubleTap() {
    _doubleTap?.cancel();
    _doubleTap = Timer(kDoubleTapTimeout, () {
      _doubleTap = null;
      if (_feedMoved) setState(() => _feedMoved = false);
    });
  }

  Future<void> pickFavorite() async {
    if (client.profileSelectionLocked || _doubleTap != null) return;
    final profile = await showFavoriteServers(context, client);
    if (!mounted || profile == null || client.profileSelectionLocked) return;
    await choose(profile, favoriteOnly: true);
  }

  Future<void> pickRecent() async {
    if (client.profileSelectionLocked || _doubleTap != null) return;
    final recent = widget.recent;
    final profile = await recent.pick(context);
    if (!mounted) return;
    if (profile == null) {
      // Clearing history only changes this page, not the VPN client.
      setState(() {});
      return;
    }
    if (recent.previous.contains(profile)) await choose(profile);
  }

  Future<void> choose(Profile profile, {bool favoriteOnly = false}) async {
    if (client.profileSelectionLocked || _doubleTap != null) return;
    guardDoubleTap();
    // A subscription update can replace a profile while its details are open.
    final index = client.indexOf(profile);
    if (index < 0 ||
        client.profiles[index].uri != profile.uri ||
        favoriteOnly && !client.profiles[index].favorite ||
        index == client.selected && !client.activeProfileMismatch) {
      return;
    }
    final applied = await runMobileAction(
      context,
      () => client.activateProfile(index),
      command: client.running ? client : null,
    );
    if (!mounted || client.indexOf(profile) != client.selected) return;
    // Android can confirm a new tunnel even when saving the local choice
    // fails. Keep the error visible alongside the confirmed server.
    if (applied ||
        client.running &&
            client.activeProfile == profile.fingerprint &&
            !client.activeProfileMismatch) {
      showSelection();
    }
  }

  Future<void> pickServer() async {
    if (client.profileSelectionLocked || client.profiles.isEmpty) {
      widget.onServers();
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (context) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: FractionallySizedBox(
          heightFactor: .90,
          child: SafeArea(
            child: Column(
              children: [
                if (MediaQuery.viewInsetsOf(context).bottom == 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 10, 8, 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Выбор сервера',
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Закрыть выбор сервера',
                          onPressed: () => Navigator.pop(context),
                          icon: const ArenaGlyph('X', size: 22),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  key: const ValueKey('quick-picker-content'),
                  child: ListenableBuilder(
                    listenable: client,
                    builder: (context, _) => MobileServers(
                      client: client,
                      quickPick: true,
                      onSelected: () {
                        if (ModalRoute.isCurrentOf(context) == true) {
                          Navigator.pop(context);
                          if (mounted) showSelection();
                        }
                      },
                      onImport: () {
                        Navigator.pop(context);
                        widget.onImport();
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _doubleTap?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final profile = client.profiles.isEmpty
        ? null
        : client.profiles[client.selected];
    final state = client.state;
    final traffic = client.status['traffic'];
    final selecting =
        client.selectingProfile && !client.running && !client.connecting;
    final pending = client.busy || client.disconnecting || selecting;
    final active = client.running && !pending;
    final canStop = active || client.connecting;
    final offline = state == 'offline';
    final needsProfile = profile == null && !canStop;
    final title = switch (state) {
      _ when client.disconnecting => 'Отключение…',
      _ when selecting => 'Сохраняем выбор…',
      _ when client.busy => client.running ? 'Смена сервера…' : 'Подключение…',
      'offline' => 'Статус VPN неизвестен',
      'running' when client.verified => 'Соединение проверено',
      'running' => 'Туннель запущен',
      'connecting' => 'Подключение…',
      'reconnecting' when client.status['scopeInvalid'] == true =>
        'Туннель приостановлен',
      'reconnecting' => 'Повторное подключение…',
      'error' => 'Ошибка подключения',
      _ => needsProfile ? 'Добавьте сервер' : 'VPN выключен',
    };

    // Both the orb and the explicit prompt issue one command. Android can
    // answer and repaint between the two taps of a double tap.
    void usePower() {
      if (pending ||
          client.busy ||
          client.disconnecting ||
          client.selectingProfile ||
          client.state != state ||
          client.profiles.elementAtOrNull(client.selected) != profile ||
          _doubleTap != null) {
        return;
      }
      guardDoubleTap();
      if (offline) {
        client.refresh();
      } else if (needsProfile) {
        widget.onImport();
      } else {
        runMobileAction(context, client.toggle, command: client);
      }
    }

    final power = Semantics(
      container: true,
      button: true,
      enabled: !pending,
      label: pending
          ? title
          : offline
          ? 'Обновить статус'
          : needsProfile
          ? 'Добавить сервер'
          : canStop
          ? 'Отключить VPN'
          : 'Подключить VPN',
      child: ArenaOrb(
        running: active,
        verified: active && client.verified,
        busy: pending,
        onPressed: usePower,
      ),
    );
    final theme = Theme.of(context).textTheme;
    Widget status({required bool compact}) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          header: true,
          child: Text(
            title,
            textAlign: TextAlign.center,
            style: (compact ? theme.titleMedium : theme.headlineSmall)
                ?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: active
                      ? colors.primary
                      : state == 'error'
                      ? colors.error
                      : colors.onSurface,
                ),
          ),
        ),
        if (!pending &&
            !offline &&
            (active && !client.verified || needsProfile)) ...[
          if (!compact || !active) const SizedBox(height: 4),
          Text(
            needsProfile
                ? 'Вставьте ссылку на сервер или подписку либо откройте файл с профилями.'
                : 'Доступ в интернет не проверен',
            textAlign: TextAlign.center,
            style: compact
                ? theme.bodySmall?.copyWith(color: colors.onSurfaceVariant)
                : TextStyle(color: colors.onSurfaceVariant),
          ),
        ] else if (!pending && !offline && !canStop && !needsProfile) ...[
          const SizedBox(height: 8),
          Center(
            child: FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(168, 48),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                textStyle: theme.labelLarge?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              onPressed: usePower,
              child: const Text('Подключить', textAlign: TextAlign.center),
            ),
          ),
        ] else if (!pending && !active)
          TextButton(
            style: TextButton.styleFrom(
              minimumSize: const Size.square(48),
              padding: const EdgeInsets.symmetric(horizontal: 4),
              textStyle: compact ? theme.labelMedium : theme.labelLarge,
            ),
            onPressed: usePower,
            child: Text(
              offline
                  ? 'Нажмите, чтобы повторить проверку'
                  : 'Нажмите, чтобы остановить подключение',
              textAlign: TextAlign.center,
            ),
          ),
        if (active) ...[
          if (!compact) const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: compact ? 8 : 12,
            runSpacing: 4,
            children: [
              if (client.uptimeSeconds >= 0 &&
                  client.status['uptimeSeconds'] != null)
                Text(
                  arenaDuration(client.uptimeSeconds),
                  semanticsLabel:
                      'Время сеанса ${arenaDuration(client.uptimeSeconds)}',
                  style: theme.titleMedium?.copyWith(
                    fontFamily: 'ArenaMono',
                    color: colors.primary,
                  ),
                ),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: colors.onSurface,
                  minimumSize: const Size(108, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: usePower,
                child: const Text('Отключить', textAlign: TextAlign.center),
              ),
            ],
          ),
        ],
        if (client.message.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            client.message,
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.error),
          ),
        ],
      ],
    );
    final ready =
        profile != null &&
        !client.activeProfileMismatch &&
        client.status['scopeInvalid'] != true &&
        !(client.connecting && client.activeProfile.isEmpty);
    final alternatives = ready && client.profiles.length > 1;
    final feed = alternatives || ready && profile.subscriptionId != null;

    void openRoutes() {
      showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => SafeArea(
          top: false,
          child: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: client,
              builder: (_, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  MobileRouting(client: client),
                  MobileVpnApps(client: client, showScope: true),
                  if (client.catalogAvailable) MobileGeoCatalog(client: client),
                ],
              ),
            ),
          ),
        ),
      );
    }

    Widget home(
      Widget actions,
      bool busy, [
      Widget? review,
      MobileSourceCommands commands = const MobileSourceCommands(),
    ]) {
      final selectedTile = profile == null
          ? const SizedBox.shrink()
          : ListTile(
              key: const ValueKey('quick-server'),
              contentPadding: const EdgeInsets.only(left: 16, right: 6),
              horizontalTitleGap: 10,
              // Prioritize the SNI over the decorative icon on small phones.
              leading: MediaQuery.sizeOf(context).width < 360
                  ? null
                  : Icon(Icons.check_circle_rounded, color: colors.primary),
              title: Text(
                mobileProfileTitle(profile),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
              subtitle: MobileProfileInfo(profile: profile, showFullSni: true),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (feed &&
                      MediaQuery.sizeOf(context).width >= 360 &&
                      MediaQuery.textScalerOf(context).scale(14) <= 18)
                    MobileLatency(client: client, profile: profile),
                  HomeProfileInfoButton(profile: profile),
                ],
              ),
              onTap: pickServer,
            );
      final routing = MobileRouting(
        client: client,
        compact: true,
        inline: feed,
        review: review,
      );
      final telemetry = <Widget>[
        // The first sample can arrive mid-tap. Keep telemetry below actions
        // so the connection controls stay in reach when rates appear.
        if (traffic
            case {'source': final String source, 'bytes': final int bytes}
            when active &&
                client.uptimeSeconds >= 0 &&
                bytes > 0 &&
                (source == 'tun' || source == 'uid'))
          MobileTraffic(
            key: ValueKey((client.liveRouteSession, source)),
            uptime: client.status['uptimeSeconds'] as int?,
            appOnly: source == 'uid',
            bytes: bytes,
            downloadRate: traffic['downloadRate'],
            uploadRate: traffic['uploadRate'],
          ),
      ];
      final details = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (client.status['scopeInvalid'] == true)
            const Text(
              'Проверьте выбор приложений в настройках после отключения VPN.',
              textAlign: TextAlign.center,
            )
          else if (client.connecting && client.activeProfile.isEmpty)
            const Text('Ждём данные о сервере', textAlign: TextAlign.center)
          else if (client.connecting &&
              (profile == null || client.activeProfileMismatch))
            const Text(
              'Сервер отсутствует в списке',
              textAlign: TextAlign.center,
            )
          else if (client.activeProfileMismatch)
            OutlinedButton(
              onPressed: widget.onServers,
              child: const Text('Выбрать другой сервер'),
            )
          else if (profile == null)
            widget.emptyActions
          else if (!feed)
            MobileCard(
              child: Column(
                children: [
                  selectedTile,
                  actions,
                  const Divider(height: 1, indent: 16, endIndent: 16),
                  routing,
                ],
              ),
            ),
          if (profile != null &&
              (client.activeProfileMismatch ||
                  client.status['scopeInvalid'] == true ||
                  client.connecting && client.activeProfile.isEmpty)) ...[
            const SizedBox(height: 10),
            MobileCard(child: MobileRouting(client: client, compact: true)),
          ],
          if (!feed) ...telemetry,
        ],
      );
      final connection = LayoutBuilder(
        builder: (context, box) {
          final split =
              box.maxWidth >= 680 || box.maxWidth >= 560 && box.maxHeight < 450;
          // A tall source header or an import notice can cover the current
          // server. Keep the picker near the power control when space is tight.
          final liftSelection =
              feed &&
              (split ||
                  box.maxHeight < 460 ||
                  box.maxWidth < 360 ||
                  MediaQuery.textScalerOf(context).scale(14) > 18);
          // On phones, keep route details with the feed. A long policy
          // summary must not push the subscription controls off the screen.
          final summary = liftSelection
              ? MobileCard(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Semantics(selected: true, child: selectedTile),
                      if (split) routing,
                    ],
                  ),
                )
              : details;
          // Keep the connection controls in place as a tunnel starts. The
          // remaining height belongs to the provider and its server list.
          final compact =
              !split &&
              box.maxWidth >= 300 &&
              (box.maxHeight < 500 || feed && alternatives);
          final orb = SizedBox.square(
            dimension: compact
                ? (box.maxHeight * .16).clamp(84.0, 136.0)
                : feed && alternatives && !split
                ? (box.maxHeight * .24).clamp(128.0, 186.0)
                : (box.maxHeight * (split ? .54 : .30)).clamp(112.0, 192.0),
            child: FittedBox(child: power),
          );
          final control = compact
              ? Row(
                  children: [
                    orb,
                    const SizedBox(width: 12),
                    Expanded(child: status(compact: true)),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    orb,
                    SizedBox(height: feed ? 4 : 12),
                    status(compact: feed && alternatives),
                  ],
                );
          // Keep the first import in reach above the orb on small phones.
          final importFirst =
              needsProfile &&
              !offline &&
              !pending &&
              !split &&
              box.maxHeight < 460 &&
              MediaQuery.textScalerOf(context).scale(14) > 18;
          final top = ConstrainedBox(
            constraints: BoxConstraints(minHeight: feed ? 0 : box.maxHeight),
            child: Padding(
              padding: feed
                  ? EdgeInsets.only(top: compact && liftSelection ? 0 : 4)
                  : const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: split
                  ? Row(
                      crossAxisAlignment: feed
                          ? CrossAxisAlignment.start
                          : CrossAxisAlignment.center,
                      children: [
                        Expanded(flex: 4, child: control),
                        const SizedBox(width: 24),
                        Expanded(flex: 5, child: summary),
                      ],
                    )
                  : Column(
                      mainAxisAlignment: compact && active
                          ? MainAxisAlignment.start
                          : MainAxisAlignment.center,
                      children: [
                        importFirst ? summary : control,
                        SizedBox(
                          height: feed
                              ? (compact && liftSelection ? 4 : 8)
                              : compact
                              ? 12
                              : 24,
                        ),
                        importFirst ? control : summary,
                      ],
                    ),
            ),
          );
          if (!feed) return SingleChildScrollView(child: top);
          return CustomScrollView(
            key: const ValueKey('home-feed'),
            controller: widget.feed,
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                sliver: MobileHomeServers(
                  client: client,
                  connection: top,
                  selectedTile: liftSelection ? null : selectedTile,
                  toolbar: actions,
                  commands: commands,
                  footer: Column(children: [if (!split) routing, ...telemetry]),
                  onChoose: busy || client.profileSelectionLocked
                      ? null
                      : choose,
                  onSource: widget.onServers,
                  onManage: manageSource,
                ),
              ),
            ],
          );
        },
      );
      final favorites = client.profiles.any((p) => p.favorite);
      final hasRecent = alternatives && widget.recent.previous.isNotEmpty;
      // A single subscription server already has routing directly beneath
      // it. Keep the extra shortcut in the existing multi-server toolbar.
      final routes = alternatives && client.androidVpn;
      final icons =
          MediaQuery.sizeOf(context).width - (hasRecent ? 48 : 0) <
          MediaQuery.textScalerOf(context).scale(favorites ? 360 : 290);
      return Column(
        children: [
          Expanded(
            child: AbsorbPointer(absorbing: _feedMoved, child: connection),
          ),
          if (alternatives || favorites)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                if (routes && favorites && icons)
                  IconButton(
                    tooltip: 'Все серверы · ${client.profiles.length}',
                    style: IconButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    onPressed: widget.onServers,
                    icon: const Icon(Icons.search),
                  )
                else if (alternatives)
                  Flexible(
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: const Size.square(48),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      onPressed: widget.onServers,
                      icon: const Icon(Icons.search, size: 20),
                      label: Text('Все серверы · ${client.profiles.length}'),
                    ),
                  ),
                if (hasRecent &&
                    !favorites &&
                    MediaQuery.sizeOf(context).width >=
                        380 * MediaQuery.textScalerOf(context).scale(14) / 14)
                  Tooltip(
                    message: 'Недавние серверы',
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: const Size.square(48),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      onPressed: client.profileSelectionLocked
                          ? null
                          : pickRecent,
                      icon: const Icon(Icons.history_rounded, size: 20),
                      label: const Text('Недавние'),
                    ),
                  )
                else if (hasRecent)
                  IconButton(
                    tooltip: 'Недавние серверы',
                    style: IconButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    onPressed: client.profileSelectionLocked
                        ? null
                        : pickRecent,
                    icon: const Icon(Icons.history_rounded),
                  ),
                if (routes)
                  if (icons)
                    IconButton(
                      tooltip: 'Маршруты',
                      style: IconButton.styleFrom(
                        minimumSize: const Size.square(48),
                      ),
                      onPressed: openRoutes,
                      icon: const Icon(Icons.alt_route_rounded),
                    )
                  else
                    TextButton(
                      onPressed: openRoutes,
                      style: TextButton.styleFrom(
                        minimumSize: const Size.square(48),
                      ),
                      child: const Text('Маршруты'),
                    ),
                if (favorites)
                  Flexible(
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: const Size.square(48),
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      onPressed: client.profileSelectionLocked
                          ? null
                          : pickFavorite,
                      icon: const Icon(Icons.star, size: 20),
                      label: const Text('Избранное'),
                    ),
                  ),
              ],
            ),
        ],
      );
    }

    if (!ready) return home(const SizedBox.shrink(), true);
    return feed
        ? MobileQuickActions(client: client, sourceHome: home)
        : MobileQuickActions(client: client, home: home);
  }
}
