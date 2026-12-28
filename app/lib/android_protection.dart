import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'arena_icons.dart';
import 'client.dart';
import 'mobile_actions.dart';

const _vpn = MethodChannel('app.velum/vpn');
typedef _Policy = ({bool alwaysOn, bool lockdown});

/// Separate OS policy from the VPN engine's running and verified states.
class AndroidProtection extends StatelessWidget {
  const AndroidProtection({super.key, required this.client});
  final VelumClient client;

  @override
  Widget build(BuildContext context) {
    if (!client.androidVpn) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: client,
      builder: (context, _) {
        final active = client.running && !client.busy;
        return _ProtectionCard(
          key: ValueKey((client, active, client.activeProfile)),
          active: active,
          autoConnect: client.settings['autoConnect'] == true,
        );
      },
    );
  }
}

class _ProtectionCard extends StatefulWidget {
  const _ProtectionCard({
    super.key,
    required this.active,
    required this.autoConnect,
  });
  final bool active;
  final bool autoConnect;

  @override
  State<_ProtectionCard> createState() => _ProtectionCardState();
}

class _ProtectionCardState extends State<_ProtectionCard> {
  late final AppLifecycleListener lifecycle;
  Future<_Policy?>? status;
  bool opening = false;

  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(onResume: refresh);
  }

  @override
  void dispose() {
    lifecycle.dispose();
    super.dispose();
  }

  Future<_Policy?> readPolicy() async {
    final data = await _vpn
        .invokeMapMethod<String, dynamic>('protection')
        .timeout(const Duration(seconds: 5));
    return switch (data) {
      {'supported': false} => null,
      {
        'supported': true,
        'alwaysOn': final bool alwaysOn,
        'lockdown': final bool lockdown,
      } =>
        (alwaysOn: alwaysOn, lockdown: lockdown),
      _ => throw const FormatException(),
    };
  }

  void refresh() {
    if (!widget.active) return;
    setState(() {
      status = null;
    });
  }

  Future<void> openSettings() async {
    if (opening) return;
    setState(() => opening = true);
    try {
      await _vpn.invokeMethod<void>('openVpnSettings');
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Не удалось открыть настройки. Найдите VPN в настройках Android.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => opening = false);
    }
  }

  Widget details(BuildContext context, AsyncSnapshot<_Policy?> snapshot) {
    if (!widget.active) {
      return const Text(
        'Для проверки подключите VPN Velum. Статус доступен с Android 10.',
      );
    }
    if (snapshot.connectionState != ConnectionState.done) {
      return const LinearProgressIndicator(
        semanticsLabel: 'Проверка защиты Android',
      );
    }
    if (snapshot.hasError) {
      return const Text(
        'Не удалось узнать статус. Проверьте настройки VPN в Android.',
      );
    }
    final policy = snapshot.data;
    if (policy == null) {
      return const Text(
        'На этой версии Android статус доступен только в системных настройках VPN.',
      );
    }
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Постоянный VPN · ${policy.alwaysOn ? "включён" : "выключен"}'),
        const SizedBox(height: 4),
        Text(
          'Блокировка без VPN · ${policy.lockdown ? "включена" : "выключена"}',
        ),
        const SizedBox(height: 8),
        Text(
          policy.lockdown ? 'Приложения вне VPN могут остаться без сети.' : 'Если туннель отключится, Android может пропустить трафик напрямую.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return FutureBuilder<_Policy?>(
      future: widget.active ? (status ??= readPolicy()) : null,
      builder: (context, snapshot) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 8, 6, 10),
            child: Row(
              children: [
                ArenaGlyph(
                  'Shield',
                  size: 19,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      'Защита Android',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          MobileCard(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 12, 12),
                  child: Row(
                    children: [
                      Expanded(child: details(context, snapshot)),
                      if (widget.active &&
                          (snapshot.hasData || snapshot.hasError))
                        IconButton(
                          tooltip: 'Обновить статус защиты',
                          onPressed:
                              snapshot.connectionState == ConnectionState.done
                              ? refresh
                              : null,
                          icon: const ArenaGlyph('RefreshCw', size: 18),
                        ),
                    ],
                  ),
                ),
                const Divider(indent: 16, endIndent: 16),
                ListTile(
                  title: const Text('Настройки VPN в Android'),
                  trailing: const ArenaGlyph('ExternalLink', size: 19),
                  onTap: opening ? null : openSettings,
                ),
                const Divider(indent: 16, endIndent: 16),
                ExpansionTile(
                  title: const Text('Если VPN не восстановился'),
                  minTileHeight: 48,
                  childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'При повторном сбое Android может остановить Velum '
                      'даже с постоянным VPN.',
                    ),
                    const SizedBox(height: 8),
                    Text(
                      widget.autoConnect
                          ? 'При запуске Velum попробует подключиться к выбранному '
                                'серверу, если VPN выключен. При возврате из фона '
                                'новой попытки не будет. Если VPN не подключился, '
                                'нажмите кнопку подключения на вкладке VPN.'
                          : 'Автоподключение выключено. На вкладке VPN выберите '
                                'сервер и нажмите кнопку подключения. Для автоматической '
                                'попытки включите «Подключаться при запуске».',
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Оставьте блокировку без VPN включённой, если вы её настроили. '
                      'После подключения проверьте доступ через туннель.',
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}
