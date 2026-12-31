import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_version.dart';
import 'backup_file.dart';
import 'client.dart';
import 'desktop_subscription_delete.dart';
import 'desktop_subscription_refresh.dart';
import 'mobile.dart';
import 'mobile_subscription_link.dart';
import 'mobile_subscription_routing.dart';
import 'profile_title.dart';
import 'arena_style.dart';
import 'arena_connection.dart';
import 'arena_settings.dart';
import 'arena_routing.dart';
import 'arena_servers.dart';
import 'arena_import.dart';
import 'arena_logs.dart';
import 'arena_inspector.dart';
import 'arena_icons.dart';
import 'subscription_agent.dart';
import 'subscription_labels.dart';
import 'subscription_privacy.dart';
import 'subscription_review_dialog.dart';
import 'tray_service.dart';
import 'exit_dialogs.dart';
import 'wireguard.dart';

void main() =>
    runApp(Platform.isAndroid ? const MobileApp() : const VelumApp());

class VelumApp extends StatefulWidget {
  const VelumApp({
    super.key,
    this.client,
    this.initialize = true,
    this.trayService,
  });
  final VelumClient? client;
  final bool initialize;
  final VelumTrayService? trayService;
  @override
  State<VelumApp> createState() => _VelumAppState();
}

class _VelumAppState extends State<VelumApp> {
  final navigatorKey = GlobalKey<NavigatorState>();
  late final VelumClient client = widget.client ?? VelumClient();
  late final VelumTrayService trayService =
      widget.trayService ?? VelumTrayService(client: client);
  late (String, ThemeMode) _appearance;

  (String, ThemeMode) get _currentAppearance => (
    client.settings['themeId'] as String? ?? 'velum-acid-violet',
    arenaThemeMode(client.settings['theme']),
  );

  @override
  void initState() {
    super.initState();
    _appearance = _currentAppearance;
    client.addListener(update);
    trayService.exitInteraction ??= ExitDialogs(navigatorKey, client);
    if (widget.initialize) {
      unawaited(client.initialize());
      unawaited(trayService.initialize());
    }
  }

  void update() {
    // Home already listens for status and traffic. Rebuilding both themes
    // on every poll also invalidates routes above Home.
    final next = _currentAppearance;
    if (mounted && next != _appearance) setState(() => _appearance = next);
  }

  @override
  void dispose() {
    client.removeListener(update);
    trayService.dispose();
    if (widget.client == null) client.dispose();
    super.dispose();
  }

  ThemeData theme(Brightness brightness) => arenaTheme(
    brightness,
    themeId: _appearance.$1,
  );

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: navigatorKey,
    title: 'Velum',
    scrollBehavior: const MaterialScrollBehavior().copyWith(scrollbars: false),
    debugShowCheckedModeBanner: false,
    theme: theme(Brightness.light),
    darkTheme: theme(Brightness.dark),
    themeMode: _appearance.$2,
    home: Home(client: client, trayService: trayService),
  );
}

const pages = <(String, IconData)>[
  ('Подключение', Icons.power_settings_new_rounded),
  ('Серверы', Icons.dns_outlined),
  ('Подписки', Icons.rss_feed_rounded),
  ('Маршрутизация', Icons.alt_route_rounded),
  ('Журнал', Icons.subject_rounded),
  ('Настройки', Icons.tune_rounded),
];

class Home extends StatefulWidget {
  const Home({super.key, required this.client, this.trayService});
  final VelumClient client;
  final VelumTrayService? trayService;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  VelumClient get client => widget.client;
  final input = TextEditingController();
  final importTitle = TextEditingController();
  final search = TextEditingController();
  int page = 0;
  bool importVisible = false;
  bool importing = false;
  bool favoritesOnly = false;
  String sort = 'name';
  String? subscriptionFilter;
  String? importError;
  String? notice;
  String? noticeError;
  bool get running => client.state == 'running';
  bool get locked => client.busy;
  Profile? get selectedProfile => client.profiles.isEmpty
      ? null
      : client.profiles[client.selected.clamp(0, client.profiles.length - 1)];

  @override
  void initState() {
    super.initState();
    client.addListener(update);
  }

  void update() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    client.removeListener(update);
    input.dispose();
    importTitle.dispose();
    search.dispose();
    super.dispose();
  }

  Future<void> action(Future<void> Function() task, {String? success}) async {
    setState(() {
      noticeError = null;
      notice = null;
    });
    try {
      await task();
      if (mounted && success != null) setState(() => notice = success);
    } on FormatException catch (e) {
      if (mounted) setState(() => noticeError = e.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => noticeError = 'Не удалось выполнить действие. Проверьте доступ к файлам и соединение со службой.',
        );
      }
    }
  }

  Future<void> import() async {
    setState(() {
      importing = true;
      importError = null;
    });
    try {
      await client.importText(
        input.text,
        title: importTitle.text.trim().isEmpty ? null : importTitle.text.trim(),
      );
      if (mounted) {
        setState(() {
          input.clear();
          importTitle.clear();
          importVisible = false;
          notice = 'Профили добавлены';
        });
      }
    } on FormatException catch (e) {
      if (mounted) setState(() => importError = e.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => importError = 'Импорт не выполнен. Проверьте ссылку, формат данных и доступ к сети.',
        );
      }
    } finally {
      if (mounted) setState(() => importing = false);
    }
  }

  void navigate(int index) {
    if (index == 4) {
      unawaited(action(client.refreshLogs));
      unawaited(showArenaLogs(context, client));
      return;
    }
    setState(() {
      page = index;
      subscriptionFilter = null;
      notice = null;
      noticeError = null;
    });
    if (index == 4) unawaited(action(client.refreshLogs));
  }

  void openImport() => unawaited(showArenaImport(context, client));

  Future<void> openUrl(String value) async {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !['https', 'http', 'mailto', 'tg'].contains(uri.scheme)) {
      return;
    }
    try {
      if (Platform.isLinux) await Process.start('xdg-open', [value]);
    } catch (_) {
      if (mounted) setState(() => noticeError = 'Не удалось открыть ссылку.');
    }
  }

  Future<void> windowAction(String action) async {
    if (action == 'close') {
      await widget.trayService?.handleWindowClose();
      return;
    }
    try {
      await const MethodChannel('velum/window').invokeMethod<void>(action);
    } on MissingPluginException { /* Keep the GUI alive when native controls are absent. */ }
  }

  void inspectServer(int index) {
    if (index < 0) return;
    final profile = client.profiles.elementAtOrNull(index);
    if (profile == null) return;
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: .75),
      builder: (context) {
        final current = client.indexOf(profile);
        if (current < 0) {
          return AlertDialog(
            content: const Text('Профиль изменился. Выберите заново.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Закрыть'),
              ),
            ],
          );
        }
        return ArenaInspector(
          client: client,
          index: current,
          onAction: (value) => unawaited(profileAction(value, profile)),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final wideDock = MediaQuery.sizeOf(context).width >= 640;
    final dockFont = wideDock ? 12.0 : 11.0;
    final extraHeight = MediaQuery.textScalerOf(context).scale(dockFont) - dockFont;
    final body = switch (page) {
      0 => ArenaConnection(
        client: client,
        onImport: openImport,
        onSubscriptions: () => navigate(2),
        onInspect: inspectServer,
        onQr: () => unawaited(showArenaImport(context, client, scan: true)),
        onOpenUrl: (url) => unawaited(openUrl(url)),
      ),
      1 => ArenaServers(
        key: ValueKey(subscriptionFilter),
        initialSubscriptionId: subscriptionFilter,
        client: client,
        onImport: openImport,
        onInspect: inspectServer,
        onQr: () => unawaited(showArenaImport(context, client, scan: true)),
        onSubscriptions: () => navigate(2),
      ),
      3 => ArenaRouting(
        client: client,
        onBack: () => navigate(0),
      ),
      5 => ArenaSettings(
        client: client,
        onRouting: () => navigate(3),
        onLogs: () => navigate(4),
        onSubscriptions: () => navigate(2),
        advancedSettings: Column(children: settingsPage()),
        appearance: client.settings,
        onAppearanceChanged: (patch) =>
            unawaited(action(() => client.saveSettings(patch))),
      ),
      _ => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 112),
            children: [
              Row(
                children: [
                  IconButton(
                    onPressed: () => navigate(0),
                    icon: const ArenaGlyph('ArrowLeft'),
                  ),
                  Text(
                    pages[page].$1,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
              ...page == 2 ? subscriptionsPage() : logsPage(),
            ],
          ),
        ),
      ),
    };
    final activeColor = scheme.isDark ? Colors.white : scheme.onSurface;
    final inactiveColor = scheme.isDark
        ? const Color(0xa6d8ccf0)
        : scheme.onSurfaceVariant;
    return Scaffold(
      body: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: ArenaBackdrop(
                patternId:
                    client.settings['patternId'] as String? ?? 'topography',
                intensity: client.settings['patternIntensity'] as int? ?? 68,
                connected: running,
              ),
            ),
            Column(
              children: [
                SizedBox(
                  height: 48,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Row(
                      children: [
                        Expanded(
                          child: GestureDetector(
                            onPanStart: (_) => unawaited(windowAction('drag')),
                            onDoubleTap: () =>
                                unawaited(windowAction('maximize')),
                            child: Row(
                              children: [
                                ShaderMask(
                                  shaderCallback: (rect) => LinearGradient(
                                    colors: [
                                      scheme.primary,
                                      scheme.isDark
                                          ? const Color(0xffc084fc)
                                          : scheme.secondary,
                                    ],
                                  ).createShader(rect),
                                  child: const Text(
                                    'VELUM',
                                    style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: 1.08,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Flexible(
                                  child: Text(
                                    'v$appVersion',
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: scheme.isDark
                                          ? const Color(0x8ce9d5ff)
                                          : scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        SizedBox(
                          key: const ValueKey('nav-3'),
                          child: arenaSmallButton(
                            'Globe',
                            'Профили маршрутизации',
                            () => navigate(page == 3 ? 0 : 3),
                            acid: client.settings['routeMode'] == 'rules',
                          ),
                        ),
                        const SizedBox(width: 6),
                        SizedBox(
                          key: const ValueKey('nav-4'),
                          child: arenaSmallButton(
                            'Terminal',
                            'Журнал и конфигурация',
                            () => navigate(4),
                          ),
                        ),
                        Container(
                          width: 1,
                          height: 16,
                          margin: const EdgeInsets.symmetric(horizontal: 8),
                          color: scheme.overlayInk.withValues(alpha: .1),
                        ),
                        for (final entry in [
                          ('Minus', 'minimize'),
                          ('Square', 'maximize'),
                          ('X', 'close'),
                        ])
                          SizedBox(
                            width: 32,
                            height: 32,
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              onPressed: () =>
                                  unawaited(windowAction(entry.$2)),
                              tooltip: entry.$2,
                              icon: ArenaGlyph(
                                entry.$1,
                                size: 14,
                                color: scheme.isDark
                                    ? const Color(0xa6e9d5ff)
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Expanded(child: body),
              ],
            ),
            Positioned(
              left: 16,
              right: 16,
              bottom: 16,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Container(
                    key: const ValueKey('arena-dock'),
                    height: (wideDock ? 52 : 66) + extraHeight.clamp(0, 40) * 1.2,
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: scheme.isDark
                          ? const Color(0xe00e071b)
                          : scheme.surfaceContainerLowest,
                      borderRadius: BorderRadius.circular(40),
                      border: Border.all(color: const Color(0x38a855f7)),
                      boxShadow: [
                        BoxShadow(
                          color: scheme.isDark
                              ? const Color(0xa6000000)
                              : const Color(0x33000000),
                          offset: const Offset(0, 14),
                          blurRadius: 40,
                        ),
                      ],
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final entry in [
                          (0, 'Share2', 'Подключение'),
                          (1, 'Server', 'Серверы'),
                          (5, 'Settings', 'Настройки'),
                        ])
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, c) => Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 2,
                                ),
                                child: TextButton(
                                  key: ValueKey('nav-${entry.$1}'),
                                  onPressed: () => navigate(entry.$1),
                                  style: TextButton.styleFrom(
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    padding: EdgeInsets.symmetric(
                                      vertical: wideDock ? 10 : 8,
                                      horizontal: 4,
                                    ),
                                    shape: StadiumBorder(
                                      side: BorderSide(
                                        color: page == entry.$1
                                            ? scheme.primary.withValues(
                                                alpha: .45,
                                              )
                                            : Colors.transparent,
                                      ),
                                    ),
                                    backgroundColor: page == entry.$1
                                        ? scheme.secondary.withValues(alpha: .2)
                                        : Colors.transparent,
                                  ),
                                  child: wideDock
                                      ? Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          children: [
                                            ArenaGlyph(
                                              entry.$2,
                                              size: 16,
                                              color: page == entry.$1
                                                  ? scheme.primary
                                                  : inactiveColor,
                                            ),
                                            const SizedBox(width: 8),
                                            Flexible(
                                              child: Text(
                                                entry.$3,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  height: 1.2,
                                                  fontWeight: FontWeight.bold,
                                                  color: page == entry.$1
                                                      ? activeColor
                                                      : inactiveColor,
                                                ),
                                              ),
                                            ),
                                          ],
                                        )
                                      : Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            ArenaGlyph(
                                              entry.$2,
                                              size: 16,
                                              color: page == entry.$1
                                                  ? scheme.primary
                                                  : inactiveColor,
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              entry.$3,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                height: 1.2,
                                                fontWeight: FontWeight.bold,
                                                color: page == entry.$1
                                                    ? activeColor
                                                    : inactiveColor,
                                              ),
                                            ),
                                          ],
                                        ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (noticeError != null || notice != null)
              Positioned(
                top: 54,
                left: 24,
                right: 24,
                child: Center(
                  child: Material(
                    color: scheme.isDark
                        ? const Color(0xff120924)
                        : scheme.surfaceContainerLowest,
                    borderRadius: BorderRadius.circular(30),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              noticeError ?? notice!,
                              style: TextStyle(
                                fontSize: 12,
                                color: noticeError != null
                                    ? scheme.error
                                    : scheme.primary,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: () => setState(() {
                              noticeError = null;
                              notice = null;
                            }),
                            icon: const ArenaGlyph('X'),
                            iconSize: 14,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget statusDot() => SizedBox(
    width: 8,
    height: 8,
    child: DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: running
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.outline,
      ),
    ),
  );
  Widget message(String text, {bool error = false}) => Padding(
    padding: const EdgeInsets.only(bottom: 20),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          error ? Icons.error_outline : Icons.check_circle_outline,
          size: 19,
          color: error
              ? Theme.of(context).colorScheme.error
              : Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              color: error
                  ? Theme.of(context).colorScheme.error
                  : Theme.of(context).colorScheme.onSurface,
            ),
          ),
        ),
      ],
    ),
  );
  Widget section(String title, String? description, Widget child) => Padding(
    padding: const EdgeInsets.only(bottom: 28),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: Theme.of(context).textTheme.titleMedium
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
        if (description != null) ...[
          const SizedBox(height: 6),
          Text(
            description,
            style: TextStyle(
              fontSize: 13,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: 18),
        child,
      ],
    ),
  );
  Widget surface(Widget child) => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerLowest,
      border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );

  List<Widget> connectionPage() {
    final title = locked
        ? 'Подключаем…'
        : !running
        ? client.state == 'offline'
              ? 'Служба недоступна'
              : 'Не подключено'
        : client.verified
        ? 'Соединение проверено'
        : 'Ядро запущено';
    return [
      Center(
        child: Column(
          children: [
            const SizedBox(height: 8),
            ArenaPowerButton(
              running: running,
              busy: locked,
              onPressed: locked || (!running && selectedProfile == null)
                  ? null
                  : () => action(client.toggle),
            ),
            const SizedBox(height: 18),
            Text(
              title,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              running
                  ? client.mode == 'tun'
                        ? 'Системный туннель активен'
                        : 'Локальный прокси активен'
                  : 'Выберите сервер и включите соединение.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 28),
      surface(
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 18,
            vertical: 8,
          ),
          leading: const Icon(Icons.dns_outlined),
          title: Text(
            selectedProfile == null
                ? 'Сервер не выбран'
                : safeProfileTitle(selectedProfile!),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            selectedProfile == null
                ? 'Добавьте свой профиль или подписку'
                : '${selectedProfile!.protocol} · ${selectedProfile!.server}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: IconButton(
            tooltip: 'Выбрать сервер',
            icon: const Icon(Icons.chevron_right),
            onPressed: () => navigate(1),
          ),
        ),
      ),
      const SizedBox(height: 12),
      surface(
        Column(
          children: [
            statusRow(
              'Служба',
              client.state == 'offline'
                  ? 'недоступна'
                  : client.managedByService
                  ? 'служба Windows'
                  : 'локальный демон',
              ok: client.state != 'offline',
            ),
            statusRow(
              'Ядро VPN',
              switch (client.engineState) {
                'running' =>
                  'запущено · ${client.status['engine'] ?? 'sing-box'}',
                'error' => 'ошибка',
                _ => 'остановлено',
              },
              ok: client.engineState == 'running',
              error: client.engineState == 'error',
            ),
            statusRow(
              'Режим',
              running
                  ? client.mode == 'tun'
                        ? 'TUN · весь трафик'
                        : 'локальный прокси'
                  : client.settings['mode'] == 'tun'
                  ? 'TUN · после подключения'
                  : 'прокси · после подключения',
            ),
            statusRow(
              'Сервер',
              selectedProfile == null
                  ? 'не выбран'
                  : client.latencyMs != null
                  ? '${safeProfileTitle(selectedProfile!)} · ${client.latencyMs} мс'
                  : safeProfileTitle(selectedProfile!),
            ),
          ],
        ),
      ),
      const SizedBox(height: 20),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          FilledButton.icon(
            onPressed: locked || (!running && selectedProfile == null)
                ? null
                : () => action(client.toggle),
            icon: locked
                ? const SizedBox(
                    width: 17,
                    height: 17,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(
                    running
                        ? Icons.stop_rounded
                        : Icons.power_settings_new_rounded,
                  ),
            label: Text(running ? 'Отключить' : 'Подключить'),
          ),
          if (running)
            OutlinedButton.icon(
              onPressed: locked ? null : () => action(client.checkConnection),
              icon: const Icon(Icons.network_check_rounded),
              label: const Text('Проверить соединение'),
            ),
          if (running)
            IconButton(
              tooltip: 'Переподключить',
              onPressed: locked ? null : () => action(client.reconnect),
              icon: const Icon(Icons.refresh_rounded),
            ),
          if (selectedProfile == null)
            OutlinedButton.icon(
              onPressed: openImport,
              icon: const Icon(Icons.add),
              label: const Text('Добавить сервер'),
            ),
        ],
      ),
      const SizedBox(height: 30),
      if (running) ...[
        section(
          'Сеанс',
          null,
          Wrap(
            spacing: 36,
            runSpacing: 20,
            children: [
              metric('Время', duration(client.uptimeSeconds)),
              metric('Получено', bytes(client.downloadTotal)),
              metric('Отправлено', bytes(client.uploadTotal)),
              if (client.latencyMs != null)
                metric('Проверка HTTPS', '${client.latencyMs} мс'),
            ],
          ),
        ),
        if (client.downloadRate != null || client.uploadRate != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 24),
            child: Text(
              '↓ ${bytes(client.downloadRate)}/с     ↑ ${bytes(client.uploadRate)}/с',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        if (client.mode != 'tun')
          section(
            'Использование прокси',
            'Подключение Velum не меняет сеть всех приложений.',
            SelectableText(
              client.status['proxy'] as String? ??
                  '127.0.0.1:${client.settings['proxyPort'] ?? 2080}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
      ],
      const Divider(),
      const SizedBox(height: 20),
      Text(
        'Закрытие окна не отключает службу. Для завершения сеанса нажмите «Отключить».',
        style: TextStyle(
          fontSize: 12,
          color: Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
    ];
  }

  Widget statusRow(String label, String value, {bool? ok, bool error = false}) {
    final colors = Theme.of(context).colorScheme;
    final color = error
        ? colors.error
        : ok == true
        ? colors.primary
        : colors.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Icon(
            error
                ? Icons.error_outline
                : ok == true
                ? Icons.check_circle_outline
                : Icons.radio_button_unchecked,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 10),
          Text(
            label,
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
          const Spacer(),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget metric(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        label,
        style: TextStyle(
          color: Theme.of(context).colorScheme.onSurfaceVariant,
          fontSize: 12,
        ),
      ),
      const SizedBox(height: 6),
      Text(
        value,
        style: Theme.of(context).textTheme.titleLarge
            ?.copyWith(fontWeight: FontWeight.w500),
      ),
    ],
  );
  String bytes(int? value) {
    if (value == null) return '—';
    const units = ['Б', 'КБ', 'МБ', 'ГБ'];
    var v = value.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${units[i]}';
  }

  String duration(int seconds) {
    final d = Duration(seconds: seconds);
    return '${d.inHours.toString().padLeft(2, '0')}:${(d.inMinutes % 60).toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  String date(DateTime? value) => value == null
      ? 'Ещё не обновлялась'
      : '${value.day.toString().padLeft(2, '0')}.${value.month.toString().padLeft(2, '0')}.${value.year} ${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

  List<Widget> serversPage() {
    final filtered = client.filteredProfiles(
      query: search.text,
      subscriptionId: subscriptionFilter,
      favoritesOnly: favoritesOnly,
      sort: sort,
    );
    return [
      if (importVisible) importPanel(),
      TextField(
        controller: search,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          labelText: 'Найти сервер',
          prefixIcon: const Icon(Icons.search),
          suffixIcon: search.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Очистить поиск',
                  onPressed: () {
                    search.clear();
                    setState(() {});
                  },
                  icon: const Icon(Icons.close),
                ),
        ),
      ),
      const SizedBox(height: 14),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          FilterChip(
            label: const Text('Избранное'),
            avatar: const Icon(Icons.star_outline, size: 17),
            selected: favoritesOnly,
            onSelected: (v) => setState(() => favoritesOnly = v),
          ),
          SizedBox(
            width: 160,
            child: DropdownButtonFormField<String>(
              initialValue: sort,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Порядок',
                isDense: true,
              ),
              items: const [
                DropdownMenuItem(value: 'name', child: Text('По имени')),
                DropdownMenuItem(value: 'latency', child: Text('По задержке')),
                DropdownMenuItem(
                  value: 'protocol',
                  child: Text('По протоколу'),
                ),
              ],
              onChanged: (v) => setState(() => sort = v ?? 'name'),
            ),
          ),
          OutlinedButton.icon(
            onPressed: client.pinging || client.profiles.isEmpty
                ? null
                : () => action(
                    () => client.pingProfiles(
                      filtered.map(client.indexOf).toList(),
                    ),
                  ),
            icon: client.pinging
                ? const SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.speed, size: 18),
            label: const Text('Проверить TCP'),
          ),
        ],
      ),
      if (client.subscriptions.isNotEmpty) ...[
        const SizedBox(height: 14),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ChoiceChip(
              label: const Text('Все'),
              selected: subscriptionFilter == null,
              onSelected: (_) => setState(() => subscriptionFilter = null),
            ),
            for (final (s, label) in labeledSubscriptions(client.subscriptions))
              ChoiceChip(
                label: Text(label),
                selected: subscriptionFilter == s.id,
                onSelected: (_) => setState(() => subscriptionFilter = s.id),
              ),
          ],
        ),
      ],
      const SizedBox(height: 22),
      if (filtered.isEmpty)
        empty(
          Icons.dns_outlined,
          client.profiles.isEmpty
              ? 'Здесь будут ваши серверы'
              : 'Серверы не найдены',
          client.profiles.isEmpty
              ? 'Импортируйте ссылку сервера, список или подписку.'
              : 'Измените поиск или фильтр.',
          actionLabel: client.profiles.isEmpty ? 'Добавить подключение' : null,
          onAction: openImport,
        ),
      for (final p in filtered) profileRow(p),
      if (filtered.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 16),
          child: Text(
            'TCP-проверка показывает доступность порта сервера, а не скорость VPN.',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
    ];
  }

  Widget profileRow(Profile p) {
    final index = client.indexOf(p);
    final selected = index == client.selected;
    return Column(
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 0,
            vertical: 5,
          ),
          selected: selected,
          leading: Icon(
            selected ? Icons.radio_button_checked : Icons.radio_button_off,
            size: 21,
          ),
          title: Row(
            children: [
              Expanded(
                child: Text(
                  safeProfileTitle(p),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
              if (p.favorite)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: Icon(
                    Icons.star_rounded,
                    size: 16,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
            ],
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text(
              '${p.protocol} · ${p.server}${p.latencyMs == null ? '' : ' · ${p.latencyMs} мс TCP'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
          onTap: locked || selected
              ? null
              : () => action(() => client.activateProfile(index)),
          trailing: PopupMenuButton<String>(
            tooltip: 'Действия с сервером',
            onSelected: (value) => profileAction(value, p),
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'favorite',
                child: Text(
                  p.favorite ? 'Убрать из избранного' : 'В избранное',
                ),
              ),
              if (p.tcpProbeSupported)
                const PopupMenuItem(
                  value: 'ping',
                  child: Text('Проверить TCP'),
                ),
              if (!p.wireGuard)
                const PopupMenuItem(
                  value: 'copy',
                  child: Text('Скопировать ссылку'),
                ),
              const PopupMenuItem(
                value: 'rename',
                child: Text('Переименовать'),
              ),
              if (!p.wireGuard)
                const PopupMenuItem(
                  value: 'edit',
                  child: Text('Изменить профиль'),
                ),
              const PopupMenuDivider(),
              PopupMenuItem(
                value: 'delete',
                enabled: !locked && !(running && selected),
                child: const Text('Удалить'),
              ),
            ],
          ),
        ),
        const Divider(),
      ],
    );
  }

  Future<void> profileAction(String value, Profile p) async {
    if (!mounted) return;
    final int index;
    try {
      index = value == 'edit'
          ? client.requireEditableProfile(p)
          : client.requireCurrentProfile(p);
    } on FormatException catch (error) {
      setState(() => noticeError = error.message);
      return;
    }
    switch (value) {
      case 'favorite':
        await action(() => client.toggleFavorite(index));
      case 'ping':
        await action(() => client.pingProfiles([index]));
      case 'copy':
        await action(
          () => Clipboard.setData(
            ClipboardData(text: client.exportProfile(index)),
          ),
          success: 'Ссылка скопирована. Она содержит данные доступа.',
        );
      case 'rename':
        final name = await textDialog(
          'Название сервера',
          'Название',
          safeProfileTitle(p),
        );
        if (mounted && name != null) {
          await action(
            () => client.rename(client.requireCurrentProfile(p), name),
          );
        }
      case 'edit':
        final uri = await textDialog(
          'Изменить профиль',
          'Ссылка сервера',
          p.uri,
          multiline: true,
        );
        if (mounted && uri != null) {
          await action(
            () => client.edit(
              client.requireEditableProfile(p),
              uri,
              safeProfileTitle(p),
            ),
          );
        }
      case 'delete':
        if (await confirm(
          'Удалить сервер?',
          'Сервер «${safeProfileTitle(p)}» будет удалён с этого устройства.'
          '${client.autoConnectRemovalNotice(p.subscriptionId, server: p)}',
        ) && mounted) {
          await action(() => client.remove(client.requireCurrentProfile(p)));
        }
    }
  }

  Widget importPanel() => Padding(
    padding: const EdgeInsets.only(bottom: 28),
    child: surface(
      Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Добавить подключение',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: 'Закрыть импорт',
                  onPressed: importing
                      ? null
                      : () => setState(() => importVisible = false),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: input,
              inputFormatters: [
                TextInputFormatter.withFunction(
                  (old, next) => isWireGuardText(next.text) ? old : next,
                ),
              ],
              minLines: 3,
              maxLines: 6,
              enabled: !importing,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Ссылка, подписка или список серверов',
                helperText: 'HTTPS, share-ссылки и Base64',
                errorText: importError,
                errorMaxLines: 4,
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: importTitle,
              enabled: !importing,
              decoration: const InputDecoration(
                labelText: 'Название подписки',
                hintText: 'Необязательно',
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton.icon(
                  onPressed: importing ? null : import,
                  icon: importing
                      ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.add),
                  label: Text(importing ? 'Импортируем…' : 'Добавить'),
                ),
                TextButton.icon(
                  onPressed: importing
                      ? null
                      : () => action(() async {
                          final value = await Clipboard.getData(
                            Clipboard.kTextPlain,
                          );
                          if (mounted && value != null) {
                            if (isWireGuardText(value.text ?? '')) {
                              throw const FormatException(
                                'Для WireGuard используйте «Добавить» → «Файл».',
                              );
                            }
                            setState(() => input.text = value.text ?? '');
                          }
                        }),
                  icon: const Icon(Icons.content_paste, size: 18),
                  label: const Text('Из буфера'),
                ),
                TextButton.icon(
                  onPressed: importing ? null : importFile,
                  icon: const Icon(Icons.file_open_outlined, size: 18),
                  label: const Text('Из файла'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );

  List<Widget> subscriptionsPage() => [
    Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        OutlinedButton.icon(
          onPressed: client.subscriptions.isEmpty || locked
              ? null
              : () => action(client.updateAllSubscriptions),
          icon: const Icon(Icons.sync),
          label: const Text('Обновить все'),
        ),
        TextButton.icon(
          onPressed: openImport,
          icon: const Icon(Icons.add),
          label: const Text('Добавить подписку'),
        ),
      ],
    ),
    const SizedBox(height: 24),
    if (client.subscriptions.isEmpty)
      empty(
        Icons.rss_feed,
        'Подписок пока нет',
        'Добавьте HTTPS-ссылку. Velum сохранит источник и сможет обновлять список серверов.',
        actionLabel: 'Добавить подписку',
        onAction: openImport,
      ),
    for (final (s, label) in labeledSubscriptions(client.subscriptions))
      Padding(
        padding: const EdgeInsets.only(bottom: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Настройки подписки',
                  onSelected: (value) async {
                    switch (value) {
                      case 'settings':
                        await subscriptionSettings(s.id);
                      case 'delete':
                        await deleteDesktopSource(context, client, s);
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'settings',
                      child: Text('Настройки подписки'),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete',
                      enabled: canDeleteDesktopSource(client, s),
                      child: const Text('Удалить'),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              'Серверы · ${client.profiles.where((p) => p.subscriptionId == s.id).length} · ${date(s.lastUpdated)}',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 7),
            Text(
              s.autoUpdate
                  ? 'Автообновление каждые ${subscriptionIntervalLabel(s.intervalMinutes)}'
                  : 'Обновление вручную',
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            if (desktopSubscriptionSummary(s, client.profiles)
                case final summary when summary.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 7),
                child: Text(summary, style: Theme.of(context).textTheme.bodySmall),
              ),
            if (s.total != null && s.total! > 0) ...[
              const SizedBox(height: 12),
              Text(
                s.usedBytes == null
                    ? 'Лимит · ${bytes(s.total)}'
                    : '${bytes(s.usedBytes)} из ${bytes(s.total)}',
                style: const TextStyle(fontSize: 12),
              ),
              if (s.usedBytes case final used?) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: (used / s.total!).clamp(0, 1),
                ),
              ],
            ],
            if (s.expires != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  'Действует до ${date(s.expires)}',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            if (s.error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  safeSubscriptionReviewMessage(s.error) ??
                      'Не удалось обновить подписку. Проверьте подключение и формат ответа.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ),
            SubscriptionRoutingTile(client: client, source: s),
            if (s.declinedReply case final reply?)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(reply.summary, style: Theme.of(context).textTheme.bodySmall),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: locked ||
                          client.updatingSubscriptions.contains(s.id)
                      ? null
                      : () => action(
                          () => refreshDesktopSubscription(
                            context,
                            client,
                            s,
                            stillVisible: () => page == 2,
                          ),
                        ),
                  icon: const Icon(Icons.sync, size: 18),
                  label: const Text('Обновить'),
                ),
                if (Uri.tryParse(s.url)?.scheme == 'https')
                  IconButton(
                    tooltip: 'Проверить ответ подписки',
                    onPressed:
                        locked || client.updatingSubscriptions.contains(s.id)
                        ? null
                        : () => reviewSubscription(context, client, s),
                    icon: const Icon(Icons.fact_check_outlined),
                  ),
                if (hasSubscriptionLink(s))
                  TextButton.icon(
                    onPressed: () => showSubscriptionLink(context, client, s),
                    icon: const Icon(Icons.link, size: 18),
                    label: const Text('Ссылка подписки'),
                  ),
                TextButton(
                  onPressed: () => setState(() {
                    subscriptionFilter = s.id;
                    page = 1;
                  }),
                  child: const Text('Показать серверы'),
                ),
              ],
            ),
            const SizedBox(height: 20),
            const Divider(),
          ],
        ),
      ),
  ];
  Future<void> subscriptionSettings(String id) async {
    final s = client.subscriptions.firstWhere((s) => s.id == id);
    final initialName = safeSubscriptionTitle(s);
    final initialAgent = sensitiveSubscriptionText(s.userAgent)
        ? ''
        : s.userAgent;
    var name = initialName;
    var userAgent = initialAgent;
    final form = GlobalKey<FormState>();
    var interval = '${s.intervalMinutes}';
    var auto = s.autoUpdate;
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: const Text('Настройки подписки'),
          content: SizedBox(
            width: 430,
            child: SingleChildScrollView(
              child: Form(
                key: form,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextFormField(
                      initialValue: name,
                      onChanged: (value) => name = value,
                      validator: (_) =>
                          name.trim().isEmpty ||
                              name.trim().length > 200 ||
                              sensitiveSubscriptionText(name)
                          ? 'Введите имя до 200 символов без ссылок и ключей.'
                          : null,
                      decoration: const InputDecoration(
                        labelText: 'Название',
                        errorMaxLines: 3,
                      ),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      initialValue: userAgent,
                      onChanged: (value) => userAgent = value,
                      validator: (_) => userAgent == initialAgent
                          ? null
                          : validateSubscriptionAgent(userAgent),
                      decoration: const InputDecoration(
                        labelText: 'User-Agent',
                        errorMaxLines: 3,
                      ),
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Автообновление'),
                      value: auto,
                      onChanged: (v) => setDialog(() => auto = v),
                    ),
                    TextFormField(
                      initialValue: interval,
                      onChanged: (value) => interval = value,
                      keyboardType: TextInputType.number,
                      validator: (_) {
                        final minutes = int.tryParse(interval.trim());
                        return minutes == null ||
                                minutes < 15 ||
                                minutes > 10080
                            ? 'Укажите от 15 до 10 080 минут.'
                            : null;
                      },
                      decoration: const InputDecoration(
                        labelText: 'Интервал в минутах',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () {
                if (!form.currentState!.validate()) return;
                Navigator.pop(context, true);
              },
              child: const Text('Сохранить'),
            ),
          ],
        ),
      ),
    );
    if (result == true && mounted && client.subscriptions.contains(s)) {
      final minutes = int.parse(interval.trim());
      await action(
        () => client.configureSubscription(
          id,
          title: name.trim() == initialName ? null : name.trim(),
          userAgent: userAgent == initialAgent ? null : userAgent,
          autoUpdate: auto == s.autoUpdate ? null : auto,
          intervalMinutes: minutes == s.intervalMinutes ? null : minutes,
        ),
      );
    }
  }

  List<Widget> logsPage() => [
    Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        OutlinedButton.icon(
          onPressed: () => action(client.refreshLogs),
          icon: const Icon(Icons.refresh),
          label: const Text('Обновить'),
        ),
        TextButton.icon(
          onPressed: client.logs.isEmpty
              ? null
              : () => action(
                  () => Clipboard.setData(
                    ClipboardData(
                      text: const JsonEncoder.withIndent('  ')
                          .convert(client.logs),
                    ),
                  ),
                  success: 'Журнал скопирован',
                ),
          icon: const Icon(Icons.copy, size: 18),
          label: const Text('Скопировать'),
        ),
      ],
    ),
    const SizedBox(height: 20),
    if (client.logs.isEmpty)
      empty(
        Icons.subject,
        'Событий пока нет',
        'Запустите соединение или обновите журнал службы.',
      ),
    for (final entry in client.logs.reversed)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              (entry['time'] ?? entry['timestamp'] ?? '').toString(),
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              (entry['message'] ?? entry['event'] ?? jsonEncode(entry))
                  .toString(),
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 10),
            const Divider(),
          ],
        ),
      ),
  ];

  List<Widget> settingsPage() => [
    section(
      'Подключение',
      'Изменения сетевых настроек применяются при следующем подключении.',
      Column(
        children: [
          setting(
            'Режим подключения',
            client.status['tunAllowed'] == true
                ? 'Служба поддерживает системный туннель.'
                : 'Для TUN запустите системную службу с сетевыми привилегиями.',
            dropdown(
              client.settings['mode'] as String? ?? 'proxy',
              const {'proxy': 'Локальный прокси', 'tun': 'Системный TUN'},
              (v) => saveSetting('mode', v),
              disabled: client.status['tunAllowed'] == true
                  ? const <String>{}
                  : const <String>{'tun'},
            ),
          ),
          setting(
            'Исходящий интерфейс',
            'Оставьте пустым для автоматического выбора.',
            editValue(
              client.settings['interface'] as String? ?? '',
              'Интерфейс',
              (v) => saveSetting('interface', v),
            ),
          ),
          setting(
            'Порт HTTP / SOCKS',
            'Локальный адрес 127.0.0.1.',
            editValue(
              '${client.settings['proxyPort'] ?? 2080}',
              'Локальный порт',
              (v) async {
                final port = int.tryParse(v);
                if (port == null || port < 1024 || port > 65535) {
                  throw const FormatException('Нужен порт от 1024 до 65535.');
                }
                await saveSetting('proxyPort', port);
              },
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Перезапуск ядра после сбоя'),
            subtitle: const Text(
              'Если служба поддерживает восстановление сеанса.',
            ),
            value: client.settings['reconnect'] as bool? ?? false,
            onChanged: locked ? null : (v) => saveSetting('reconnect', v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Маршрутизировать IPv6 в TUN'),
            value: client.settings['ipv6'] as bool? ?? true,
            onChanged: locked ? null : (v) => saveSetting('ipv6', v),
          ),
          setting(
            'MTU',
            'Размер пакета TUN, 1280–9000.',
            editValue('${client.settings['mtu'] ?? 1400}', 'MTU', (v) async {
              final mtu = int.tryParse(v);
              if (mtu == null || mtu < 1280 || mtu > 9000) {
                throw const FormatException('MTU должен быть от 1280 до 9000.');
              }
              await saveSetting('mtu', mtu);
            }),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('TLS-фрагментация'),
            subtitle: const Text(
              'Настройка совместимости; может замедлить соединение.',
            ),
            value: client.settings['fragment'] as bool? ?? false,
            onChanged: locked ? null : (v) => saveSetting('fragment', v),
          ),
        ],
      ),
    ),
    const Divider(),
    const SizedBox(height: 24),
    section(
      'DNS',
      'Удалённый DNS используется через прокси. Bootstrap сервера выполняется до подключения.',
      Column(
        children: [
          setting(
            'Удалённый DNS',
            'Например, https://1.1.1.1/dns-query.',
            editValue(
              client.settings['dns'] as String? ?? 'https://1.1.1.1/dns-query',
              'Удалённый DNS',
              (v) => saveSetting('dns', v),
            ),
          ),
          setting(
            'Прямой DNS',
            'local — системный резолвер.',
            editValue(
              client.settings['directDns'] as String? ?? 'local',
              'Прямой DNS',
              (v) => saveSetting('directDns', v),
            ),
          ),
        ],
      ),
    ),
    const Divider(),
    const SizedBox(height: 24),
    section(
      'Внешний вид',
      null,
      setting(
        'Тема',
        'Системная тема следует настройкам рабочего стола.',
        dropdown(client.settings['theme'] as String? ?? 'dark', const {
          'system': 'Системная',
          'light': 'Светлая',
          'dark': 'Тёмная',
        }, (v) => saveSetting('theme', v)),
      ),
    ),
    const Divider(),
    const SizedBox(height: 24),
    section(
      'Резервная копия',
      'Содержит ссылки и данные доступа. Храните её в надёжном месте.',
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          OutlinedButton.icon(
            onPressed: () => backupExport(),
            icon: const Icon(Icons.save_alt),
            label: const Text('Экспортировать'),
          ),
          OutlinedButton.icon(
            onPressed: locked || running ? null : () => backupRestore(),
            icon: const Icon(Icons.restore),
            label: const Text('Восстановить'),
          ),
        ],
      ),
    ),
    if (running)
      Padding(
        padding: const EdgeInsets.only(bottom: 20),
        child: Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed: locked ? null : () => action(client.reconnect),
            icon: const Icon(Icons.refresh),
            label: const Text('Применить и переподключить'),
          ),
        ),
      ),
    Text(
      'Velum · открытый исходный код\nGPL-3.0-or-later',
      style: TextStyle(
        fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  ];
  Widget setting(String title, String? description, Widget control) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 13),
    child: LayoutBuilder(
      builder: (context, box) {
        final label = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
            ),
            if (description != null) ...[
              const SizedBox(height: 5),
              Text(
                description,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        );
        if (box.maxWidth < 560) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [label, const SizedBox(height: 12), control],
          );
        }
        return Row(
          children: [
            Expanded(child: label),
            const SizedBox(width: 24),
            SizedBox(width: 230, child: control),
          ],
        );
      },
    ),
  );
  Widget dropdown(
    String value,
    Map<String, String> options,
    Future<void> Function(String) changed, {
    Set<String> disabled = const <String>{},
  }) => DropdownButtonFormField<String>(
    key: ValueKey('$value-${options.keys.join()}'),
    initialValue: options.containsKey(value) ? value : options.keys.first,
    isExpanded: true,
    items: options.entries
        .map(
          (e) => DropdownMenuItem(
            value: e.key,
            enabled: !disabled.contains(e.key),
            child: Text(e.value),
          ),
        )
        .toList(),
    onChanged: locked
        ? null
        : (v) {
            if (v != null) unawaited(changed(v));
          },
  );
  Widget editValue(
    String value,
    String label,
    Future<void> Function(String) save,
  ) => OutlinedButton(
    onPressed: locked
        ? null
        : () async {
            final result = await textDialog(label, label, value);
            if (result != null) await action(() => save(result));
          },
    child: Row(
      children: [
        Expanded(
          child: Text(
            value.isEmpty ? 'Автоматически' : value,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.left,
          ),
        ),
        const SizedBox(width: 8),
        const Icon(Icons.edit_outlined, size: 16),
      ],
    ),
  );
  Future<void> saveSetting(String key, dynamic value) => action(
    () => client.saveSettings({key: value}),
    success: 'Настройка сохранена',
  );
  Future<void> backupExport() async {
    if (client.profiles.any((p) => p.wireGuard) &&
        !await confirm(
          'Сохранить ключи WireGuard?',
          'Полная копия содержит закрытые ключи без шифрования. Сохраните её в защищённом месте.',
        )) {
      return;
    }
    final location = await getSaveLocation(
      suggestedName: 'velum-backup.json',
      acceptedTypeGroups: const [
        XTypeGroup(label: 'JSON', extensions: ['json']),
      ],
    );
    if (location == null || !mounted) return;
    await action(() async {
      final backup = client.exportBackup();
      await writeBackupFile(
        File(location.path),
        (stream) => stream.writeString(backup),
      );
    }, success: 'Резервная копия сохранена');
  }

  Future<void> backupRestore() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'JSON', extensions: ['json']),
      ],
    );
    if (file == null || !mounted) return;
    if (!await confirm(
      'Заменить текущие данные?',
      'Серверы, подписки и настройки будут заменены данными из резервной копии. '
      'Автоподключение выключится. Перед подключением проверьте исключения '
      'и заново подтвердите нужные правила подписок.',
    )) {
      return;
    }
    await action(() async {
      if (await file.length() > 4 * 1024 * 1024) {
        throw const FormatException('Резервная копия больше 4 МБ.');
      }
      await client.restoreBackup(await file.readAsString());
    }, success: 'Резервная копия восстановлена');
  }

  Future<void> importFile() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'Профили и подписки',
          extensions: ['txt', 'json', 'conf'],
        ),
      ],
    );
    if (file == null || !mounted) return;
    await action(() async {
      if (await file.length() > 1024 * 1024) {
        throw const FormatException('Файл больше 1 МБ.');
      }
      final value = await file.readAsString();
      if (isWireGuardText(value)) {
        throw const FormatException(
          'Для WireGuard используйте «Добавить» → «Файл».',
        );
      }
      input.text = value;
    });
  }

  Future<String?> textDialog(
    String title,
    String label,
    String value, {
    bool multiline = false,
  }) {
    // The field owns its controller through the dialog's exit animation.
    var draft = value;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 480,
          child: TextFormField(
            initialValue: value,
            onChanged: (text) => draft = text,
            autofocus: true,
            minLines: multiline ? 3 : 1,
            maxLines: multiline ? 6 : 1,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: label),
            onFieldSubmitted: multiline
                ? null
                : (text) => Navigator.pop(context, text.trim()),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, draft.trim()),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
  }

  Future<bool> confirm(String title, String body) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Продолжить'),
            ),
          ],
        ),
      ) ??
      false;
  Widget empty(
    IconData icon,
    String title,
    String body, {
    String? actionLabel,
    VoidCallback? onAction,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 36),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 30, color: Theme.of(context).colorScheme.outline),
        const SizedBox(height: 16),
        Text(title, style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          body,
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        if (actionLabel != null) ...[
          const SizedBox(height: 20),
          OutlinedButton.icon(
            onPressed: onAction,
            icon: const Icon(Icons.add),
            label: Text(actionLabel),
          ),
        ],
      ],
    ),
  );
}
