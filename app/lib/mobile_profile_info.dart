import 'package:flutter/material.dart';

import 'client.dart';
import 'wireguard.dart';

/// Describe the supplied settings, not the result of a network handshake.
String mobileTransport(Profile profile) {
  if (profile.wireGuard) return 'WireGuard · UDP';
  final uri = Uri.parse(profile.uri);
  final fields = uri.queryParameters;
  final parts = [profile.protocol];
  if (uri.scheme == 'vless' || uri.scheme == 'vmess' && !isVmessJson(uri)) {
    switch (fields['type']) {
      case 'xhttp' || 'splithttp':
        parts.add('XHTTP');
      case null || '' || 'tcp' || 'raw':
        parts.add('TCP');
      case 'ws':
        parts.add('WS');
      case 'grpc':
        parts.add('gRPC');
    }
    if (fields['security'] == 'reality') parts.add('REALITY');
    if (fields['security'] == 'tls') parts.add('TLS');
    if (fields['flow'] == 'xtls-rprx-vision') parts.add('VISION');
  }
  return parts.join(' · ');
}

class MobileProfileInfo extends StatelessWidget {
  const MobileProfileInfo({super.key, required this.profile});
  final Profile profile;

  @override
  Widget build(BuildContext context) {
    final sni = profile.sni;
    final transport = mobileTransport(profile);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          transport,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.labelMedium
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        Text(
          sni.isEmpty ? profile.server : 'SNI · $sni',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            fontFamily: 'ArenaMono',
          ),
        ),
      ],
    );
  }
}

Future<bool?> showProfileInfo(
  BuildContext context,
  Profile profile, {
  VelumClient? picker,
}) {
  final host = profile.server;
  final sni = profile.sni;
  return showModalBottomSheet<bool>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(profile.name, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 12),
            for (final (label, text) in [
              ('Протокол и транспорт', mobileTransport(profile)),
              (
                'Адрес сервера',
                '${host.contains(":") ? "[$host]" : host}:${profile.port}',
              ),
              if (!profile.wireGuard)
                (
                  'SNI из профиля',
                  sni.isEmpty ? 'Отдельное имя не задано или некорректно' : sni,
                ),
            ]) ...[
              Text(
                label,
                style: Theme.of(context).textTheme.labelLarge
                    ?.copyWith(color: Theme.of(context).colorScheme.primary),
              ),
              SelectableText(text),
              const SizedBox(height: 14),
            ],
            if (profile.wireGuard)
              const Text('$wireGuardHint\n\n$wireGuardSecret')
            else
              const Text(
                'Здесь показаны настройки профиля. Успех соединения с сервером проверяется отдельно.',
              ),
            const SizedBox(height: 16),
            if (picker == null)
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Готово'),
              )
            else ...[
              ListenableBuilder(
                listenable: picker,
                builder: (context, _) {
                  final index = picker.indexOf(profile);
                  if (index < 0 || picker.profiles[index].uri != profile.uri) {
                    return const Text('Сервер изменился. Выберите его заново.');
                  }
                  return FilledButton(
                    onPressed: picker.profileSelectionLocked
                        ? null
                        : () => Navigator.pop(context, true),
                    child: const Text('Выбрать сервер'),
                  );
                },
              ),
              TextButton(
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                onPressed: () => Navigator.pop(context),
                child: const Text('К списку'),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}
