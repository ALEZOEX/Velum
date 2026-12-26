import 'package:flutter/material.dart';

import 'client.dart';
import 'wireguard.dart';

/// Describe the supplied settings, not the result of a network handshake.
String mobileTransport(Profile profile, {bool details = false}) {
  if (profile.wireGuard) return 'WireGuard · UDP';
  final uri = Uri.parse(profile.uri);
  final parts = [profile.protocol];
  if (uri.scheme == 'trojan' && !details) return profile.protocol;
  if (const {'vless', 'vmess', 'trojan'}.contains(uri.scheme)) {
    final fields = uri.queryParameters;
    Object? type = fields['type'];
    Object? security = fields['security'];
    if (isVmessJson(uri)) {
      try {
        final data = decodeVmessJson(profile.uri);
        type = data['net'];
        security = data['tls'];
      } on FormatException {
        return profile.protocol;
      }
    }
    switch (type) {
      case 'xhttp' || 'splithttp':
        parts.add('XHTTP');
      case null || '' || 'tcp' || 'raw':
        parts.add('TCP');
      case 'ws':
        parts.add('WS');
      case 'grpc':
        parts.add('gRPC');
      case 'httpupgrade':
        parts.add('HTTPUpgrade');
    }
    if (security == 'reality') parts.add('REALITY');
    if (security == 'tls' ||
        uri.scheme == 'trojan' && (security == null || security == '')) {
      parts.add('TLS');
    }
    if (fields['flow'] == 'xtls-rprx-vision') parts.add('VISION');
  }
  return parts.join(' · ');
}

// Imported labels and legacy VMess addresses may contain entire share links.
final _sensitive = RegExp(
  r'://|(?:private[ _-]?key|presharedkey|password|token|secret|authorization)\s*[:=]|BEGIN .*PRIVATE KEY',
  caseSensitive: false,
);

String _endpoint(Profile profile) {
  final host = profile.server;
  if (!Profile.validServerName(host)) return 'Некорректный адрес';
  final address = host.contains(':') ? '[$host]' : host;
  return '$address:${profile.port}';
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
            Text(
              _sensitive.hasMatch(profile.name)
                  ? profile.protocol
                  : profile.name,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            for (final (label, text) in [
              ('Протокол и транспорт', mobileTransport(profile, details: true)),
              ('Адрес сервера', _endpoint(profile)),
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
