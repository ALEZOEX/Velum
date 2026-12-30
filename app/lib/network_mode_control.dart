import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'arena_style.dart';
import 'client.dart';
import 'linux_install_hint.dart';
import 'linux_service.dart';

/// Selects the configured network mode and explains its actual system effect.
class NetworkModeControl extends StatelessWidget {
  const NetworkModeControl({
    super.key,
    required this.client,
    this.compact = false,
  });
  final VelumClient client;
  final bool compact;

  Future<void> _change(BuildContext context, String? mode) async {
    if (mode == null || client.busy || client.state == 'running') return;
    if (mode == 'tun' && !client.tunAllowed) return;
    try {
      await client.saveSettings({'mode': mode});
    } on FormatException catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.message)));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Не удалось сохранить режим подключения.'),
          ),
        );
      }
    }
  }

  static Future<void> showServiceDialog(
    BuildContext context,
    VelumClient client,
  ) => showDialog<void>(
    context: context,
    builder: (_) => _ServiceManagementDialog(client: client),
  );

  String _modeDescription(String mode) {
    if (mode == 'tun') {
      if (!client.tunAllowed) {
        return 'Текущая служба не может включить TUN. Установите системную службу Velum, чтобы направлять трафик всей системы.';
      }
      if (!client.running) {
        return 'После подключения трафик системы будет направлен в TUN с учётом правил маршрутизации.';
      }
      return client.verified
          ? 'Системный туннель работает с учётом ваших правил маршрутизации.'
          : 'Туннель запущен. Доступ в интернет не проверен.';
    }
    if (client.systemProxyStatus == SystemProxyStatus.enabled) {
      return client.running
          ? 'Прокси включён в ОС. Его используют приложения, которые учитывают системные настройки.'
          : 'Прокси включён в ОС. Для доступа к сайтам запустите соединение.';
    }
    return 'Системный трафик не перенаправляется. Этот режим работает только для приложений, настроенных на прокси Velum, либо включите системный прокси.';
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: client,
    builder: (context, _) {
      final running = client.state == 'running';
      final configured = client.settings['mode'] == 'tun' ? 'tun' : 'proxy';
      final effective = running && client.mode.isNotEmpty
          ? client.mode
          : configured;
      final colors = Theme.of(context).colorScheme;
      final warning = colors.isDark ? Colors.amber : colors.warningInk;
      final desktop = client.systemProxyEnvironment.trim();
      final unsupported = desktop.isEmpty
          ? 'Системный прокси недоступен'
          : 'Системный прокси: не поддерживается ($desktop)';
      final proxy = client.status['proxy'] ??
          '127.0.0.1:${client.settings['proxyPort'] ?? 2080}';
      final picker = DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: const ValueKey('network-mode-picker'),
          value: configured,
          isDense: true,
          isExpanded: true,
          style: TextStyle(
            fontFamily: 'ArenaSans',
            fontSize: 12,
            color: colors.onSurface,
          ),
          items: [
            const DropdownMenuItem(
              value: 'proxy',
              child: Text(
                'Локальный прокси',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            DropdownMenuItem(
              value: 'tun',
              enabled: client.tunAllowed,
              child: Text(
                client.tunAllowed ? 'Весь трафик · TUN' : 'TUN · нужна служба',
              ),
            ),
          ],
          onChanged: client.busy || running
              ? null
              : (value) => _change(context, value),
        ),
      );
      if (compact) return SizedBox(width: 156, child: picker);
      return Container(
        key: const ValueKey('network-mode-status'),
        margin: const EdgeInsets.only(top: 12, bottom: 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colors.surfaceContainerLowest.withValues(alpha: .86),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: colors.outlineVariant),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  effective == 'tun' ? Icons.alt_route : Icons.cable,
                  size: 18,
                  color: colors.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    effective == 'tun'
                        ? 'Системный туннель TUN'
                        : 'Локальный прокси',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(child: picker),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              _modeDescription(effective),
              style: TextStyle(
                fontSize: 12,
                color: colors.onSurfaceVariant,
                height: 1.5,
              ),
            ),
            if (effective == 'proxy') ...[
              if (client.changingLinuxConsole) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(
                  semanticsLabel: 'Меняем состояние локального прокси',
                ),
              ] else if (client.canStartLinuxConsole) ...[
                const SizedBox(height: 12),
                FilledButton.icon(
                  key: const ValueKey('linux-console-start'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 48),
                  ),
                  onPressed: () => client.changeLinuxConsole(start: true),
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: const Text('Запустить без службы'),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Запустится только локальный процесс. Затем выберите сервер и нажмите кнопку подключения. Для игр и всего компьютера нужна служба TUN.',
                  style: TextStyle(fontSize: 12, height: 1.4),
                ),
              ] else if (client.ownsLinuxConsole) ...[
                const SizedBox(height: 8),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Text('Локальный режим'),
                    if (client.canStopLinuxConsole)
                      TextButton.icon(
                        key: const ValueKey('linux-console-stop'),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 48),
                        ),
                        onPressed: () => client.changeLinuxConsole(start: false),
                        icon: const Icon(Icons.stop_circle_outlined, size: 20),
                        label: const Text('Остановить локальный режим'),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerLow.withValues(alpha: .6),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                      color: colors.outlineVariant.withValues(alpha: .5)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          client.systemProxyStatus == SystemProxyStatus.enabled
                              ? Icons.language
                              : (client.systemProxyStatus ==
                                      SystemProxyStatus.conflict
                                  ? Icons.warning_amber_rounded
                                  : Icons.language),
                          size: 16,
                          color: client.systemProxyStatus ==
                                  SystemProxyStatus.enabled
                              ? colors.primary
                              : (client.systemProxyStatus ==
                                        SystemProxyStatus.conflict
                                    ? warning
                                    : colors.onSurfaceVariant),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                !client.systemProxySupported
                                    ? unsupported
                                    : client.systemProxyStatus ==
                                            SystemProxyStatus.enabled
                                        ? 'Системный прокси: применен в ОС'
                                        : client.systemProxyStatus ==
                                                SystemProxyStatus.conflict
                                            ? 'Системный прокси: конфликт в ОС'
                                            : 'Системный прокси: выключен в ОС',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: client.systemProxyStatus ==
                                          SystemProxyStatus.enabled
                                      ? colors.primary
                                      : (client.systemProxyStatus ==
                                                SystemProxyStatus.conflict
                                            ? warning
                                            : colors.onSurface),
                                ),
                              ),
                              if (client.systemProxyStatus ==
                                      SystemProxyStatus.enabled &&
                                  !running)
                                Text(
                                  'В ОС выбран прокси $proxy, но ядро не запущено.',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: colors.isDark
                                        ? Colors.amber.shade700
                                        : colors.warningInk,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (client.systemProxySupported)
                          Switch(
                            value: client.settings['systemProxy'] == true,
                            onChanged: (val) =>
                                client.setSystemProxyEnabled(val),
                          ),
                      ],
                    ),
                    const Divider(height: 12, thickness: 0.5),
                    Row(
                      children: [
                        Icon(
                          client.proxyInboundActive
                              ? Icons.sensors
                              : Icons.sensors_off_outlined,
                          size: 15,
                          color: client.proxyInboundActive
                              ? colors.primary
                              : colors.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            client.proxyInboundActive
                                ? 'Локальный прокси активен ($proxy)'
                                : 'Локальный прокси остановлен',
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Icon(
                          running && client.verified
                              ? Icons.check_circle_outline
                              : Icons.help_outline,
                          size: 15,
                          color: running && client.verified
                              ? colors.primary
                              : colors.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            !running
                                ? 'Соединение выключено'
                                : client.verified
                                ? 'Доступ через прокси проверен'
                                : 'Доступ через прокси не проверен',
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
            if (effective == 'proxy' && running)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SelectableText(
                  'SOCKS5 / HTTP: $proxy',
                  style: const TextStyle(fontSize: 12, fontFamily: 'ArenaMono'),
                ),
              ),
            if (running)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Для смены режима сначала отключите соединение.',
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            if (!client.tunAllowed)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => showServiceDialog(context, client),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.only(top: 8),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text(
                    'Как включить VPN для всей системы',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );
}

class _ServiceManagementDialog extends StatefulWidget {
  const _ServiceManagementDialog({required this.client});
  final VelumClient client;

  @override
  State<_ServiceManagementDialog> createState() =>
      _ServiceManagementDialogState();
}

class _ServiceManagementDialogState extends State<_ServiceManagementDialog> {
  VelumClient get client => widget.client;
  LinuxServiceState? _linuxState;
  LinuxInstallMode? _installMode;
  bool _verifyWindowsOnly = false;
  bool _checkingExistingWindowsService = false;
  bool _loading = false;
  String? _error;
  String? _copyFeedback;

  @override
  void initState() {
    super.initState();
    if (!client.usesWindowsService && Platform.isLinux) {
      _checkLinux();
    }
  }

  Future<void> _checkLinux() async {
    setState(() {
      _loading = true;
      _error = null;
      _copyFeedback = null;
    });
    // A terminal install can finish between the client's periodic API polls.
    if (_linuxState != null) {
      await client.refresh();
      if (!mounted) return;
    }
    final s = await client.checkLinuxServiceState();
    if (!mounted) return;
    final mode = s == LinuxServiceState.notInstalled && !client.ownsLinuxConsole
        ? await client.linuxInstallMode()
        : null;
    if (mounted) {
      setState(() {
        _linuxState = s;
        _installMode = mode;
        _loading = false;
      });
    }
  }

  Future<void> _runAction(
    Future<void> Function() action,
    String successMessage,
  ) async {
    if (_loading && client.usesWindowsService) return;
    setState(() {
      _loading = true;
      _error = null;
      _copyFeedback = null;
    });
    try {
      await action();
      if (!mounted) return;
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(successMessage)),
      );
    } on FormatException catch (e) {
      if (e.message == 'trusted-installer-required') {
        if (mounted) {
          setState(() {
            _loading = false;
            _installMode = LinuxInstallMode.unsafe;
            _error = 'Установщик больше не найден.';
          });
        }
      } else {
        // Cancelling Polkit is recoverable. Only offer another attempt
        // after checking the installer again.
        final rechecked = _installMode == LinuxInstallMode.polkit
            ? await client.linuxInstallMode()
            : _installMode;
        if (mounted) {
          setState(() {
            _loading = false;
            _installMode = rechecked;
            if (e is WindowsServiceUnavailable) _verifyWindowsOnly = true;
            _error = e.message;
          });
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Не удалось выполнить операцию управления службой.';
        });
      }
    }
  }

  Future<void> _checkExistingWindowsService() async {
    _checkingExistingWindowsService = true;
    try {
      await client.verifyWindowsService();
    } on WindowsServiceUnavailable {
      // No installer ran. Keep the installation action available.
      throw const FormatException(
        'Не удалось подтвердить доступ к службе Velum с поддержкой TUN. '
        'Проверьте, запущена ли служба и есть ли у вас доступ к ней. '
        'Если службы ещё нет, нажмите «Установить службу».',
      );
    } finally {
      _checkingExistingWindowsService = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (client.usesWindowsService) {
      const ready = 'Служба Velum запущена и доступна.';
      return PopScope(
        canPop: !_loading,
        child: AlertDialog(
          scrollable: true,
          title: const Text('Системный туннель TUN (Windows)'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_loading)
                Text(
                  _verifyWindowsOnly || _checkingExistingWindowsService
                      ? 'Проверяем доступ к службе…'
                      : 'Подтвердите установку в UAC. Ждём запуска службы…',
                )
              else if (_error != null)
                Text(_error!, style: TextStyle(color: colors.error))
              else
                const Text(
                  'Для системного туннеля нужна служба Velum. '
                  'Подтвердите установку в UAC под текущей учётной записью. '
                  'Само приложение работает без прав администратора.\n\n'
                  'Если служба уже установлена, нажмите «Проверить службу». '
                  'Для проверки не нужны права администратора. '
                  'Перед обновлением удалите старую службу '
                  'по инструкции README-WINDOWS.txt.',
                ),
            ],
          ),
          actions: [
            FilledButton(
              onPressed: _loading
                  ? null
                  : () => _runAction(
                        _verifyWindowsOnly
                            ? client.verifyWindowsService
                            : client.installWindowsService,
                        ready,
                      ),
              child: Text(
                _verifyWindowsOnly ? 'Проверить доступ' : 'Установить службу',
              ),
            ),
            if (!_verifyWindowsOnly)
              TextButton(
                onPressed: _loading
                    ? null
                    : () => _runAction(_checkExistingWindowsService, ready),
                child: const Text('Проверить службу'),
              ),
            TextButton(
              onPressed: _loading ? null : () => Navigator.pop(context),
              child: const Text('Закрыть'),
            ),
          ],
        ),
      );
    }

    return ListenableBuilder(
      listenable: client,
      builder: (_, _) => _linuxDialog(colors),
    );
  }

  Widget _linuxDialog(ColorScheme colors) {
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.shield_outlined, size: 22, color: colors.primary),
          const SizedBox(width: 8),
          const Expanded(child: Text('Управление службой Linux')),
          if (_loading)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildStatusHeader(colors),
            const SizedBox(height: 12),
            _buildStatusDescription(colors),
            if (client.linuxServiceReadOnly && !_loading)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Text(
                  'Для управления службой завершите текущую операцию, '
                  'отключите VPN и системный прокси Velum.',
                ),
              ),
            if (_linuxState == LinuxServiceState.running ||
                _linuxState == LinuxServiceState.installedStopped)
              _upgradeHelp(),
            if (_error != null) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.errorContainer.withValues(alpha: .35),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: colors.error.withValues(alpha: .5)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _error!,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onErrorContainer,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      actions: _buildActions(),
    );
  }

  Widget _buildStatusHeader(ColorScheme colors) {
    final (icon, color, text) = switch (_linuxState) {
      LinuxServiceState.running => (
        Icons.check_circle_outline,
        colors.isDark ? const Color(0xff4ade80) : colors.primary,
        'Служба активна: TUN готов',
      ),
      LinuxServiceState.installedStopped => (
        Icons.pause_circle_outline,
        colors.isDark ? const Color(0xfffbbf24) : colors.warningInk,
        'Служба установлена, но остановлена',
      ),
      LinuxServiceState.unavailable => (
        Icons.error_outline,
        colors.isDark ? const Color(0xfffb7185) : colors.error,
        'Служба активна, но API недоступен',
      ),
      LinuxServiceState.notInstalled => (
        Icons.info_outline,
        colors.isDark ? const Color(0xff94a3b8) : colors.onSurfaceVariant,
        'Служба не установлена',
      ),
      LinuxServiceState.checkError => (
        Icons.warning_amber_outlined,
        colors.isDark ? const Color(0xfff87171) : colors.error,
        'Ошибка проверки systemd',
      ),
      null => (
        Icons.sync,
        colors.onSurfaceVariant,
        'Проверка состояния службы...',
      ),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .15),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: .4)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusDescription(ColorScheme colors) => switch (_linuxState) {
    LinuxServiceState.running => ListenableBuilder(
      listenable: client,
      builder: (context, _) => Text(
        client.status['serviceMode'] == 'systemd' && client.tunAllowed
            ? client.tunProcessUpdateNotice ??
                'Служба поддерживает правила для приложений в TUN.'
            : 'Системная служба velum.service запущена.',
        style: const TextStyle(fontSize: 12, height: 1.4),
      ),
    ),
    LinuxServiceState.installedStopped => const Text(
      'Служба зарегистрирована в systemd, но сейчас остановлена. '
      'Нажмите «Запустить службу» для старта без необходимости открывать терминал.',
      style: TextStyle(fontSize: 12, height: 1.4),
    ),
    LinuxServiceState.unavailable => const Text(
      'Процесс службы активен в systemd, но REST API на 127.0.0.1:27841 не отвечает. '
      'Попробуйте перезапустить службу.',
      style: TextStyle(fontSize: 12, height: 1.4),
    ),
    LinuxServiceState.notInstalled => _installInstructions(),
    LinuxServiceState.checkError => const Text(
      'Не удалось получить статус от systemd. Проверьте, что systemd работает '
      'в качестве системы инициализации ОС.',
      style: TextStyle(fontSize: 12, height: 1.4),
    ),
    null => const SizedBox.shrink(),
  };

  late final _installCommand = linuxInstallCommand(Platform.resolvedExecutable);

  // The installed Polkit helper only has the existing service files.
  // A different bundle must be reviewed and installed from that bundle.
  Widget _upgradeHelp() => ExpansionTile(
    title: const Text('Как обновить службу'),
    tilePadding: EdgeInsets.zero,
    childrenPadding: const EdgeInsets.only(bottom: 8),
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ListenableBuilder(
        listenable: client,
        builder: (context, _) {
          if (client.protectionMayBeActive || client.disconnecting ||
              client.ownsLinuxConsole) {
            return const Text(
              'Сначала отключите VPN и системный прокси Velum. '
              'Если запущен локальный режим, остановите его.',
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Откройте Velum из нового проверенного архива. '
                'Перезапуск службы оставит старую версию. '
                'Установщик заменит файлы службы и запустит её. '
                'Удалять подписки не нужно.',
              ),
              const SizedBox(height: 8),
              Text(_installCommand.startsWith('(')
                  ? 'Для установки из открытого комплекта выполните в терминале'
                  : 'Выполните в терминале из новой папки bundle'),
              const SizedBox(height: 8),
              SelectableText(_installCommand, style: const TextStyle(fontSize: 12)),
              _copyCommandButton(),
              const SizedBox(height: 8),
              const Text(
                'Если терминал запросит пароль, введите его там. '
                'После успешной установки нажмите «Проверить службу».',
              ),
            ],
          );
        },
      ),
    ],
  );

  Widget _copyCommandButton() => FilledButton.icon(
    onPressed: _loading ? null : () async {
      try {
        await Clipboard.setData(ClipboardData(text: _installCommand));
        if (mounted) {
          setState(() => _copyFeedback = 'Команда скопирована.');
        }
      } on PlatformException {
        if (mounted) {
          setState(() {
            _copyFeedback = 'Ошибка копирования. Повторить';
          });
        }
      }
    },
    icon: const Icon(Icons.copy, size: 14),
    label: Text(_copyFeedback ?? 'Скопировать команду'),
  );

  Widget _installInstructions() {
    if (client.ownsLinuxConsole) {
      return const Text(
        'Локальный режим занимает порт службы. Закройте это окно, отключите '
        'соединение и нажмите «Остановить локальный режим» на главном экране. '
        'Затем снова откройте инструкцию для TUN.',
      );
    }
    if (_installMode == LinuxInstallMode.unsafe || _installMode == null) {
      return const Text(
        'Не удалось проверить файлы службы. Проверьте сумму архива, '
        'распакуйте его в новую пустую папку и откройте Velum из неё.',
      );
    }
    if (_installMode == LinuxInstallMode.polkit) {
      return const Text(
        'Для игр через TUN нужна служба Velum. Нажмите «Установить через Polkit» '
        'и подтвердите установку в системном окне. Затем выберите TUN.',
      );
    }
    final location = _installCommand.startsWith('(')
        ? 'Откройте терминал'
        : 'Откройте терминал в распакованной папке bundle или в корне исходников';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Для игр через TUN нужна служба Velum. Без неё локальный прокси '
          'работает только для приложений, настроенных на него.\n\n'
          'Используйте только проверенный комплект Velum. $location, '
          'вставьте команду и подтвердите установку паролем sudo.',
        ),
        const SizedBox(height: 8),
        SelectableText(_installCommand, style: const TextStyle(fontSize: 12)),
        const SizedBox(height: 8),
        const Text('После установки нажмите «Проверить службу», выберите TUN '
            'и подключите профиль.'),
      ],
    );
  }

  List<Widget> _buildActions() {
    if (_linuxState == null) {
      return [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
      ];
    }

    final actions = <Widget>[];
    final readOnly = _loading || client.linuxServiceReadOnly;

    if (_linuxState == LinuxServiceState.running ||
        _linuxState == LinuxServiceState.unavailable ||
        _linuxState == LinuxServiceState.installedStopped ||
        (_linuxState == LinuxServiceState.notInstalled &&
            !client.ownsLinuxConsole)) {
      actions.add(
        TextButton(
          onPressed: _loading ? null : _checkLinux,
          child: const Text('Проверить службу'),
        ),
      );
    }

    switch (_linuxState!) {
      case LinuxServiceState.installedStopped:
        actions.add(
          FilledButton.icon(
            onPressed: readOnly
                ? null
                : () => _runAction(
                      () => client.startLinuxService(),
                      'Служба Velum запущена. Режим TUN доступен.',
                    ),
            icon: const Icon(Icons.play_arrow, size: 16),
            label: const Text('Запустить службу'),
          ),
        );
        actions.add(
          TextButton(
            onPressed: readOnly
                ? null
                : () => _runAction(
                      () => client.uninstallLinuxService(),
                      'Служба Velum удалена из системы.',
                    ),
            child: const Text('Удалить службу'),
          ),
        );
        break;

      case LinuxServiceState.running:
        actions.add(
          OutlinedButton.icon(
            onPressed: readOnly
                ? null
                : () => _runAction(
                      () => client.stopLinuxService(),
                      'Служба Velum остановлена.',
                    ),
            icon: const Icon(Icons.stop, size: 16),
            label: const Text('Остановить службу'),
          ),
        );
        break;

      case LinuxServiceState.unavailable:
        actions.add(
          FilledButton.icon(
            onPressed: readOnly
                ? null
                : () => _runAction(
                      () => client.startLinuxService(restart: true),
                      'Служба перезапущена.',
                    ),
            icon: const Icon(Icons.refresh, size: 16),
            label: const Text('Перезапустить службу'),
          ),
        );
        break;

      case LinuxServiceState.notInstalled:
        if (client.ownsLinuxConsole) break;
        if (_installMode == LinuxInstallMode.unsafe || _installMode == null) {
          break;
        }
        if (_installMode == LinuxInstallMode.polkit) {
          actions.add(
            TextButton(
              onPressed: readOnly
                  ? null
                  : () => _runAction(
                      () => client.installLinuxService(),
                      'Служба Velum установлена и запущена.',
                    ),
              child: const Text('Установить через Polkit'),
            ),
          );
        } else {
          actions.add(_copyCommandButton());
        }
        break;

      case LinuxServiceState.checkError:
        actions.add(
          TextButton.icon(
            onPressed: _loading ? null : _checkLinux,
            icon: const Icon(Icons.refresh, size: 14),
            label: const Text('Повторить проверку'),
          ),
        );
        break;
    }

    actions.add(
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Закрыть'),
      ),
    );

    return actions;
  }
}
