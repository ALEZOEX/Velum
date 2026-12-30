import 'package:flutter/material.dart';

import 'client.dart';
import 'guard_dialog.dart';
import 'network_mode_control.dart';
import 'arena_icons.dart';
import 'arena_style.dart';

class ArenaSettings extends StatefulWidget {
  static const palettes = [
    (
      'velum-acid-violet',
      'Velum Кислотный Фиолет',
      'Глубокий фиолетовый космос с кислотно-лаймовым неоном',
      [Color(0xff150a2a), Color(0xffa855f7), Color(0xffb8ff14)],
    ),
    (
      'hyper-amethyst',
      'Гипер-Аметист',
      'Насыщенный ультрафиолет с ярким шартрезом',
      [Color(0xff190b36), Color(0xff9333ea), Color(0xffccff00)],
    ),
    (
      'cyber-orchid',
      'Кибер-Орхидея',
      'Пурпурно-фиолетовый градиент и кислотная мята',
      [Color(0xff1a0b2b), Color(0xffd946ef), Color(0xff80ff72)],
    ),
    (
      'acid-matrix',
      'Кислотный Импульс',
      'Тёмный обсидиан с кислотным лаймом и фиолетовым отблеском',
      [Color(0xff080910), Color(0xff8b5cf6), Color(0xffa3ff12)],
    ),
    (
      'incy-emerald',
      'INCY Классическая',
      'Оригинальная тёмно-зелёная палитра INCY',
      [Color(0xff0b140d), Color(0xff2d5a36), Color(0xff9ef01a)],
    ),
  ];
  static const patterns = [
    ('topography', 'Топографические волны'),
    ('hex-grid', 'Кибер-соты (Hex)'),
    ('cyber-circuit', 'Диагональный контур'),
    ('dot-constellation', 'Матрица точек'),
    ('aurora-clean', 'Чистая Аврора'),
    ('rings', 'Кольца'),
    ('diamonds', 'Ромбы'),
    ('triangles', 'Треугольники'),
    ('crosses', 'Крестики'),
    ('orbital', 'Орбиты'),
    ('silk', 'Шёлковые волны'),
    ('prism', 'Призма'),
    ('starmap', 'Звёздная карта'),
    ('bloom', 'Лепестки'),
    ('interference', 'Интерференция'),
  ];

  const ArenaSettings({
    super.key,
    required this.client,
    required this.onRouting,
    required this.onLogs,
    required this.onSubscriptions,
    required this.advancedSettings,
    this.appearance = const {},
    this.onAppearanceChanged,
  });
  final VelumClient client;
  final VoidCallback onRouting, onLogs, onSubscriptions;
  final Widget advancedSettings;
  final Map<String, dynamic> appearance;
  final ValueChanged<Map<String, dynamic>>? onAppearanceChanged;
  @override
  State<ArenaSettings> createState() => _ArenaSettingsState();
}

class _ArenaSettingsState extends State<ArenaSettings> {
  String screen = 'main';
  late Map<String, dynamic> appearance = {...widget.appearance};
  VelumClient get client => widget.client;
  bool get locked =>
      client.busy || client.running || client.connecting || client.disconnecting;
  ColorScheme get colors => Theme.of(context).colorScheme;
  Color get acid => colors.primary;
  Color get secondary => colors.onSurfaceVariant;
  Future<void> save(Map<String, dynamic> patch) async {
    try {
      await client.saveSettings(patch);
      if (mounted) setState(() {});
    } on FormatException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Не удалось сохранить настройки.')),
        );
      }
    }
  }

  void appearanceChange(Map<String, dynamic> patch) {
    setState(() => appearance.addAll(patch));
    widget.onAppearanceChanged?.call(patch);
  }

  // Only read the journal on entry or after a dialog. Never poll nftables.
  Future<GuardReading>? _guard;
  bool _guardOpen = false;

  void _readGuard() {
    _guard = client.supportsKillSwitch ? client.readGuard() : null;
  }

  @override
  void initState() {
    super.initState();
    _readGuard();
  }

  @override
  void didUpdateWidget(ArenaSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (client != oldWidget.client || client.supportsKillSwitch != (_guard != null)) {
      _readGuard();
    }
  }

  String _systemProxySubtitle() {
    if (!client.systemProxySupported) {
      return 'Не поддерживается (${client.systemProxyEnvironment})';
    }
    switch (client.systemProxyStatus) {
      case SystemProxyStatus.enabled:
        final endpoint = client.status['proxy'] ??
            '127.0.0.1:${client.settings['proxyPort'] ?? 2080}';
        final status = !client.proxyInboundActive
            ? 'Локальный прокси не запущен'
            : client.verified
            ? 'Соединение проверено'
            : 'Доступ в интернет не проверен';
        return 'Прокси включён в ОС ($endpoint) · $status';
      case SystemProxyStatus.conflict:
        return 'Конфликт: системный прокси в ОС изменен сторонней программой';
      case SystemProxyStatus.error:
        return 'Ошибка чтения/записи настроек ОС';
      case SystemProxyStatus.disabled:
        if (client.settings['systemProxy'] == true) {
          return client.running
              ? 'Выключен в ОС (проверьте подключение)'
              : 'Выключен в ОС · активируется автоматически при старте VPN';
        }
        return 'Выключен в ОС';
      case SystemProxyStatus.unsupported:
        return 'Не поддерживается в текущем окружении';
    }
  }

  Future<void> _toggleSystemProxy(bool enable) async {
    try {
      await client.setSystemProxyEnabled(enable);
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Ошибка настройки прокси: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: SingleChildScrollView(
        key: PageStorageKey('arena-settings-$screen'),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 112),
        child: screen == 'main' ? mainScreen() : subScreen(),
      ),
    ),
  );

  Widget mainScreen() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        'Настройки',
        style: TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w800,
          letterSpacing: -.5,
        ),
      ),
      const SizedBox(height: 20),
      group('Оформление', [
        row(
          Icons.palette_outlined,
          'Тема оформления',
          ArenaSettings.palettes
              .firstWhere(
                (p) => p.$1 == (appearance['themeId'] ?? 'velum-acid-violet'),
                orElse: () => ArenaSettings.palettes.first,
              )
              .$2,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              swatches(
                ArenaSettings.palettes
                    .firstWhere(
                      (p) =>
                          p.$1 ==
                          (appearance['themeId'] ?? 'velum-acid-violet'),
                      orElse: () => ArenaSettings.palettes.first,
                    )
                    .$4,
                14,
              ),
              const SizedBox(width: 8),
              chevron(),
            ],
          ),
          onTap: () => setState(() => screen = 'theme'),
          accent: true,
        ),
      ]),
      group('Соединение', [
        row(
          Icons.hub_outlined,
          'Режим работы',
          client.settings['mode'] == 'tun'
              ? client.tunAllowed
                    ? 'Трафик системы с учётом правил'
                    : 'Для TUN требуется системная служба'
              : 'Для приложений, которые используют прокси Velum',
          trailing: NetworkModeControl(client: client, compact: true),
          accent: true,
        ),
        if (client.supportsLinuxService)
          row(
            Icons.dns_outlined,
            'Служба Velum',
            client.tunAllowed
                ? 'Проверить состояние или обновить службу'
                : 'Установить или запустить службу для TUN',
            trailing: chevron(),
            onTap: () => NetworkModeControl.showServiceDialog(context, client),
          ),
        row(
          Icons.bolt_outlined,
          'Автоподключение',
          'Подключаться при запуске приложения',
          trailing: toggle(
            client.settings['autoConnect'] == true,
            (v) => save({'autoConnect': v}),
            label: 'Автоподключение',
          ),
          accent: true,
        ),
        if (client.supportsGuardJournal)
          FutureBuilder<GuardReading>(
            future: _guard,
            builder: (context, snapshot) => row(
              Icons.shield_outlined,
              'Kill Switch',
              !_guardOpen &&
                      snapshot.connectionState == ConnectionState.done &&
                      snapshot.data?.managed == true
                  ? 'Включён по журналу · блокировка сохраняется без VPN'
                  : 'Блокировка сети при обрыве VPN · фильтр Linux',
              trailing: chevron(),
              onTap: () async {
                if (_guardOpen) return;
                setState(() => _guardOpen = true);
                try {
                  await showDialog<void>(
                    context: context,
                    builder: (_) => GuardDialog(client: client),
                  );
                } finally {
                  if (mounted) {
                    setState(() {
                      _guardOpen = false;
                      _readGuard();
                    });
                  }
                }
              },
            ),
          )
        else
          row(
            Icons.shield_outlined,
            'Блокировка при обрыве',
            'Velum не блокирует прямой выход в сеть при обрыве VPN.',
          ),
        row(
          Icons.wifi,
          'Порт локального прокси',
          'HTTP и SOCKS5 · 127.0.0.1:${client.settings['proxyPort'] ?? 2080}',
          trailing: chevron(),
          onTap: () => setState(() => screen = 'advanced'),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            row(
              Icons.language,
              'Системный прокси',
              _systemProxySubtitle(),
              trailing: toggle(
                client.settings['systemProxy'] == true,
                !client.systemProxySupported
                    ? null
                    : (v) => _toggleSystemProxy(v),
                label: 'Системный прокси',
              ),
              iconColor: client.settings['systemProxy'] == true
                  ? acid
                  : (client.systemProxyStatus == SystemProxyStatus.conflict
                      ? colors.warningInk
                      : null),
            ),
            if (client.settings['systemProxy'] == true &&
                client.systemProxyStatus == SystemProxyStatus.conflict)
              Padding(
                padding: const EdgeInsets.only(left: 48, right: 16, bottom: 8),
                child: Text(
                  'Внимание: системные настройки прокси были изменены сторонней программой.',
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.warningInk.withValues(alpha: .9),
                  ),
                ),
              ),
            if (client.systemProxyStatus == SystemProxyStatus.enabled &&
                !client.running)
              Padding(
                padding: const EdgeInsets.only(left: 48, right: 16, bottom: 8),
                child: Text(
                  'Внимание: системный прокси активен, но VPN не подключен. Сайты станут доступны после подключения к серверу.',
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.warningInk.withValues(alpha: .9),
                  ),
                ),
              ),
            if (!client.systemProxySupported &&
                client.systemProxyUnsupportedReason.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 48, right: 16, bottom: 8),
                child: Text(
                  client.systemProxyUnsupportedReason,
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.isDark
                        ? Colors.white.withValues(alpha: .5)
                        : secondary,
                  ),
                ),
              ),
          ],
        ),
        row(
          Icons.vertical_align_bottom_outlined,
          'Сворачивать в системный трей',
          'Если трей доступен, закрытие окна не прервёт соединение',
          trailing: toggle(
            client.settings['minimizeToTray'] == true,
            (v) => save({'minimizeToTray': v}),
            label: 'Сворачивать в системный трей',
          ),
        ),
      ]),
      group('Туннель', [
        row(
          Icons.account_tree_outlined,
          'Правила общего профиля',
          client.settings['routeMode'] == 'rules'
              ? 'Применяется первое совпавшее правило'
              : 'Глобальный режим · сохранённые правила выключены',
          trailing: toggle(
            client.settings['routeMode'] == 'rules',
            locked ? null : (v) => save({'routeMode': v ? 'rules' : 'global'}),
            label: 'Правила общего профиля',
          ),
          accent: true,
        ),
        row(
          Icons.apps_outlined,
          'Профили маршрутизации',
          client.running && client.activeProfileMismatch
              ? 'Проверьте сервер и правила текущего подключения.'
              : client.usingSubscriptionRouting
              ? 'Действуют правила подписки. Для изменения общего профиля отключитесь.'
              : locked
              ? 'Для редактирования правил отключитесь.'
              : 'Для правил по приложениям выберите «Добавить правило» → «Процесс». '
                    'Определение процесса зависит от ОС и режима подключения.',
          trailing: chevron(),
          onTap: widget.onRouting,
          accent: true,
        ),
        row(
          Icons.grid_view_outlined,
          'Фрагментирование',
          'Фрагментация TLS ClientHello',
          trailing: toggle(
            client.settings['fragment'] == true,
            locked ? null : (v) => save({'fragment': v}),
            label: 'Фрагментирование',
          ),
          accent: true,
        ),
        row(
          Icons.language,
          'IPv6 в TUN',
          'Выбор IPv4 не блокирует IPv6 за пределами туннеля.',
          trailing: select(
            client.settings['ipv6'] == true ? 'dual' : 'ipv4',
            const {'dual': 'IPv4 + IPv6', 'ipv4': 'IPv4'},
            locked ? null : (v) => save({'ipv6': v == 'dual'}),
          ),
        ),
        row(
          null,
          'Прямые исключения',
          locked
              ? 'Для изменения исключений отключитесь.'
              : '«Действия с профилем» → «Прямые исключения». Домены и подсети учитываются после правил.',
          trailing: chevron(),
          onTap: widget.onRouting,
        ),
      ]),
      group('Подписки', [
        row(
          Icons.sync_outlined,
          'Автообновление подписок',
          'Настраивается отдельно для каждого провайдера',
          trailing: chevron(),
          onTap: widget.onSubscriptions,
        ),
        row(
          null,
          'Проверка TCP после обновления',
          'Обновите одну подписку вручную и нажмите «Проверить TCP». '
          'Проверяются только порты серверов при отключённом VPN.',
          trailing: chevron(),
          onTap: widget.onSubscriptions,
        ),
      ]),
      group('О приложении', [
        row(
          Icons.memory_outlined,
          'Журнал и настройки клиента',
          'Просмотр событий подключения и диагностика',
          trailing: chevron(),
          onTap: widget.onLogs,
          accent: true,
        ),
        row(
          Icons.tune_outlined,
          'Дополнительные настройки',
          'DNS, MTU, интерфейс, данные и резервные копии',
          trailing: chevron(),
          onTap: () => setState(() => screen = 'advanced'),
        ),
        row(
          Icons.restart_alt,
          'Сбросить настройки по умолчанию',
          null,
          iconColor: colors.isDark ? const Color(0xfffb7185) : colors.error,
          onTap: locked ? null : reset,
        ),
      ]),
      Text(
        'Velum Desktop · sing-box',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 11, color: secondary.withValues(alpha: .7)),
      ),
    ],
  );

  Future<void> reset() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Сбросить настройки?'),
        scrollable: true,
        content: const Text(
          'Профили маршрутизации и их правила будут удалены. '
          'Серверы и подписки сохранятся.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Сбросить'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await save(Map<String, dynamic>.from(defaultSettings));
    }
  }

  Widget subScreen() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          squareBack(),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              screen == 'theme' ? 'Тема оформления' : 'Дополнительные настройки',
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
          ),
          TextButton(
            onPressed: () => setState(() => screen = 'main'),
            child: Text(
              'Готово',
              style: TextStyle(
                color: acid,
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      if (screen == 'theme')
        ...themeScreen()
      else
        widget.advancedSettings,
    ],
  );

  List<Widget> themeScreen() => [
    const SizedBox(height: 16),
    row(
      Icons.brightness_6_outlined,
      'Режим темы',
      null,
      trailing: select(client.settings['theme'] as String? ?? 'dark', const {
        'system': 'Системная',
        'dark': 'Тёмная',
        'light': 'Светлая',
      }, (v) => save({'theme': v})),
    ),
    card(
      Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              children: [
                Text(
                  'VELUM',
                  style: TextStyle(
                    color: acid,
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1,
                  ),
                ),
                const Spacer(),
                Text(
                  'Предпросмотр',
                  style: TextStyle(color: acid, fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: colors.isDark
                    ? Colors.black.withValues(alpha: .3)
                    : colors.surfaceContainerLow,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: Colors.white.withValues(alpha: .08)),
              ),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: acid.withValues(alpha: .16),
                    ),
                    child: ArenaGlyph('Shield', size: 20, color: acid),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Пример сервера',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Финляндия · Хельсинки #1',
                          style: TextStyle(fontSize: 11),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
    const SizedBox(height: 14),
    for (final palette in ArenaSettings.palettes)
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: card(
          InkWell(
            borderRadius: BorderRadius.circular(24),
            onTap: widget.onAppearanceChanged == null
                ? null
                : () => appearanceChange({'themeId': palette.$1}),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: palette.$4[1].withValues(alpha: .16),
                    ),
                    child: ArenaGlyph(
                      'Palette',
                      size: 16,
                      color: palette.$4[2],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          palette.$2,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          palette.$3,
                          style: TextStyle(fontSize: 12, color: secondary),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  swatches(palette.$4, 16),
                  const SizedBox(width: 10),
                  if ((appearance['themeId'] ?? 'velum-acid-violet') ==
                      palette.$1)
                    Container(
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: palette.$4[2],
                      ),
                      child: const ArenaGlyph(
                        'Check',
                        color: Color(0xff0b0616),
                        size: 14,
                      ),
                    ),
                ],
              ),
            ),
          ),
          borderColor:
              (appearance['themeId'] ?? 'velum-acid-violet') == palette.$1
              ? palette.$4[2]
              : null,
        ),
      ),
    const SizedBox(height: 6),
    card(
      Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                ArenaGlyph('Sparkles', size: 16, color: acid),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Фоновый узор и градиенты',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '${appearance['patternIntensity'] ?? 60}%',
                  style: TextStyle(fontSize: 12, color: secondary),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final pattern in ArenaSettings.patterns)
                  ChoiceChip(
                    label: Text(
                      pattern.$2,
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected:
                        (appearance['patternId'] ?? 'topography') == pattern.$1,
                    onSelected: widget.onAppearanceChanged == null
                        ? null
                        : (_) => appearanceChange({'patternId': pattern.$1}),
                    showCheckmark: false,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              (appearance['patternId'] ?? 'topography') == 'aurora-clean'
                  ? 'В «Чистой Авроре» узора нет, поэтому яркость не меняется.'
                  : 'Яркость узора: слева он незаметен, справа — заметнее. Градиент не меняется.',
              style: TextStyle(fontSize: 12, color: secondary),
            ),
            Slider(
              semanticFormatterCallback: (value) =>
                  'Яркость узора: ${value.round()}%',
              value: ((appearance['patternIntensity'] as num?) ?? 60)
                  .toDouble()
                  .clamp(0, 100),
              min: 0,
              max: 100,
              onChanged:
                  widget.onAppearanceChanged == null ||
                      appearance['patternId'] == 'aurora-clean'
                  ? null
                  : (v) => appearanceChange({'patternIntensity': v.round()}),
            ),
          ],
        ),
      ),
    ),
  ];

  Widget group(String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 6),
          child: Text(
            title.toUpperCase(),
            style: TextStyle(
              fontSize: 11,
              letterSpacing: 1,
              fontWeight: FontWeight.w700,
              color: secondary.withValues(alpha: .85),
            ),
          ),
        ),
        card(
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: colors.overlayInk.withValues(alpha: .06),
                    ),
                  children[i],
                ],
              ],
            ),
          ),
        ),
      ],
    ),
  );
  Widget card(Widget child, {Color? borderColor}) => Container(
    decoration: BoxDecoration(
      color: colors.panel,
      borderRadius: BorderRadius.circular(24),
      border: Border.all(color: borderColor ?? const Color(0x38a855f7)),
    ),
    child: child,
  );
  Widget row(
    IconData? icon,
    String title,
    String? description, {
    Widget? trailing,
    VoidCallback? onTap,
    bool accent = false,
    Color? iconColor,
  }) => InkWell(
    onTap: onTap,
    borderRadius: BorderRadius.circular(12),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        children: [
          if (icon != null) ...[
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: accent
                    ? acid.withValues(alpha: .14)
                    : const Color(0x33a855f7),
                borderRadius: BorderRadius.circular(12),
              ),
              child: glyph(
                icon,
                size: 16,
                color: iconColor ?? (accent ? acid : secondary),
              ),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: iconColor,
                  ),
                ),
                if (description != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    description,
                    style: TextStyle(
                      fontSize: 11,
                      color: secondary,
                      height: 1.35,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 10), trailing],
        ],
      ),
    ),
  );
  Widget glyph(IconData icon, {double size = 16, Color? color}) {
    final names = <IconData, String>{
      Icons.palette_outlined: 'Palette',
      Icons.language: 'Globe',
      Icons.hub_outlined: 'Network',
      Icons.bolt_outlined: 'Zap',
      Icons.shield_outlined: 'ShieldAlert',
      Icons.wifi: 'Wifi',
      Icons.desktop_windows_outlined: 'Monitor',
      Icons.account_tree_outlined: 'GitBranch',
      Icons.apps_outlined: 'AppWindow',
      Icons.grid_view_outlined: 'Grid',
      Icons.sync_outlined: 'RefreshCw',
      Icons.memory_outlined: 'Cpu',
      Icons.tune_outlined: 'Settings',
      Icons.restart_alt: 'RotateCcw',
      Icons.brightness_6_outlined: 'Palette',
    };
    return ArenaGlyph(names[icon] ?? 'Settings', size: size, color: color);
  }

  Widget toggle(
    bool value,
    ValueChanged<bool>? onChanged, {
    String? label,
  }) => Semantics(
    label: label,
    toggled: value,
    enabled: onChanged != null,
    onTap: onChanged == null ? null : () => onChanged(!value),
    child: Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onChanged == null ? null : () => onChanged(!value),
        borderRadius: BorderRadius.circular(12),
        excludeFromSemantics: true,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          width: 44,
          height: 24,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: value
                ? acid
                : colors.isDark
                ? Colors.white.withValues(alpha: .16)
                : colors.outline,
            borderRadius: BorderRadius.circular(12),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colors.isDark
                    ? const Color(0xff0b0616)
                    : colors.onPrimary,
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x33000000),
                    blurRadius: 2,
                    offset: Offset(0, 1),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  Widget select(
    String value,
    Map<String, String> options,
    ValueChanged<String>? onChanged,
  ) => Container(
    height: 32,
    padding: const EdgeInsets.symmetric(horizontal: 10),
    decoration: BoxDecoration(
      color: colors.isDark ? const Color(0x55140a26) : colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.white.withValues(alpha: .1)),
    ),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        value: value,
        isDense: true,
        style: TextStyle(
          fontFamily: 'ArenaSans',
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: Theme.of(context).colorScheme.onSurface,
        ),
        items: [
          for (final entry in options.entries)
            DropdownMenuItem(value: entry.key, child: Text(entry.value)),
        ],
        onChanged: onChanged == null
            ? null
            : (v) {
                if (v != null) onChanged(v);
              },
        icon: const ArenaGlyph('ChevronDown', size: 14),
      ),
    ),
  );
  Widget chevron() => ArenaGlyph('ChevronRight', size: 16, color: secondary);
  Widget swatches(List<Color> colors, double size) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final color in colors)
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color,
              border: Border.all(color: Colors.white.withValues(alpha: .15)),
            ),
          ),
        ),
    ],
  );
  Widget squareBack() => SizedBox(
    width: 36,
    height: 36,
    child: OutlinedButton(
      onPressed: () => setState(() => screen = 'main'),
      style: OutlinedButton.styleFrom(
        padding: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        side: const BorderSide(color: Color(0x33c084fc)),
      ),
      child: Semantics(
        label: 'Назад к настройкам',
        child: const ArenaGlyph('ArrowLeft', size: 16),
      ),
    ),
  );
}
