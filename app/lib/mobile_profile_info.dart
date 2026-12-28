import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'subscription_agent.dart';
import 'wireguard.dart';

/// Describe the supplied settings, not the result of a network handshake.
String mobileTransport(Profile profile, {bool details = false}) {
  if (profile.wireGuard) return 'WireGuard · UDP';
  final raw = profile.uri;
  final uri = Uri.parse(raw);
  return _mobileTransport(uri, displayVmessFields(raw, uri), details: details);
}

// Only the displayed text goes into the search index. Keep decoded settings
// local to this call, including when a legacy VMess link fails validation.
String mobileSearchLabel(Profile profile) {
  final raw = profile.uri;
  final uri = Uri.parse(raw);
  final data = displayVmessFields(raw, uri);
  final server = Profile.serverLabel(uri, data);
  final host = server.contains(':') ? '[$server]' : server;
  final port = Profile.portNumber(raw, uri, data);
  final sni = Profile.explicitSni(uri, data);
  return [
    _displayTitle(uri, profile.name),
    '$host:$port',
    if (sni.isNotEmpty) 'SNI $sni',
    raw.startsWith('wireguard://')
        ? 'WireGuard · UDP'
        : _mobileTransport(uri, data),
  ].join(' ').toLowerCase();
}

String _mobileTransport(
  Uri uri,
  Map<String, dynamic>? data, {
  bool details = false,
}) {
  final protocol = Profile.protocolLabel(uri.scheme);
  final parts = [protocol];
  if (uri.scheme == 'trojan' && !details) return protocol;
  if (const {'vless', 'vmess', 'trojan'}.contains(uri.scheme)) {
    final fields = uri.queryParameters;
    Object? type = fields['type'];
    Object? security = fields['security'];
    if (isVmessJson(uri)) {
      if (data == null) return protocol;
      type = data['net'];
      security = data['tls'];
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

final _uuid = RegExp(
  r'[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}',
  caseSensitive: false,
);

bool _containsCredential(Uri uri, String value) {
  if (_uuid.hasMatch(value)) return true;
  if (uri.scheme != 'vless') return false;
  return (uri.queryParametersAll['pbk'] ?? const <String>[]).any(
    (key) => key.isNotEmpty && value.contains(key),
  );
}

// Profile instances are immutable. Never retain a decoded URI or a raw
// credential in the display cache. A rename or refresh replaces the key.
final _displayTitles = Expando<String>();

String mobileProfileTitle(Profile profile) => _displayTitles[profile] ??=
    _displayTitle(Uri.parse(profile.uri), profile.name);

// Search and details already have a parsed URI. Keep it local to each call.
String _displayTitle(Uri uri, String title) =>
    sensitiveSubscriptionText(title) || _sensitiveTitle(uri, title)
    ? Profile.protocolLabel(uri.scheme)
    : title;

// A share link's fragment can repeat credentials without their field names.
bool _sensitiveTitle(Uri uri, String title) {
  if (_sensitive.hasMatch(title) || _containsCredential(uri, title)) {
    return true;
  }
  if (uri.scheme != 'vless') return false;
  if (uri.userInfo.isNotEmpty) {
    if (title.contains(uri.userInfo)) return true;
    try {
      if (title.contains(Uri.decodeComponent(uri.userInfo))) return true;
    } on FormatException {
      return true;
    }
  }
  for (final entry in uri.queryParametersAll.entries) {
    if (const {
      'path',
      'privatekey',
      'private_key',
      'private-key',
    }.contains(entry.key.toLowerCase())) {
      for (final value in entry.value) {
        if (value.isNotEmpty && value != '/' && title.contains(value)) {
          return true;
        }
      }
    }
  }
  return false;
}

// Host is a separate HTTP authority, never a source of TLS identity. Avoid
// parsing an arbitrary URL here: only accept a DNS name and an optional port.
String _authority(Uri uri, String tlsName) {
  final hosts = uri.queryParametersAll['host'] ?? const [''];
  if (hosts.length != 1) return 'Host скрыт';
  final host = hosts.single;
  if (host.isEmpty) {
    return tlsName.isEmpty ? 'Не задан' : 'Из настроек TLS · $tlsName';
  }
  final parts = host.split(':');
  if (parts.length > 2 ||
      !RegExp(r'\.[a-zA-Z][a-zA-Z0-9-]*\.?$').hasMatch(parts.first) ||
      !Profile.validServerName(parts.first) ||
      _containsCredential(uri, host)) {
    return 'Host скрыт';
  }
  if (parts.length == 2) {
    final digits = parts.last;
    final port = int.tryParse(digits) ?? 0;
    if (!RegExp(r'^\d{1,5}$').hasMatch(digits) || port < 1 || port > 65535) {
      return 'Host скрыт';
    }
  }
  return host;
}

String _defaultTlsName(Uri uri) {
  if (uri.scheme != 'vless' ||
      uri.queryParameters['security'] != 'tls' ||
      !const {
        null,
        '',
        'tcp',
        'xhttp',
        'splithttp',
      }.contains(uri.queryParameters['type']) ||
      !Profile.validServerName(uri.host) ||
      _containsCredential(uri, uri.host) ||
      uri.host == 'frommitm') {
    return '';
  }
  // An empty Profile.sni can also mean invalid or conflicting names.
  for (final entry in uri.queryParametersAll.entries) {
    if (entry.value.length != 1) return '';
    if (const {
          'sni',
          'servername',
          'server_name',
          'peer',
        }.contains(entry.key.toLowerCase()) &&
        entry.value.single.isNotEmpty) {
      return '';
    }
  }
  return uri.host;
}

class _CopySni extends StatefulWidget {
  const _CopySni(this.name);
  final String name;

  @override
  State<_CopySni> createState() => _CopySniState();
}

class _CopySniState extends State<_CopySni> {
  bool? copied;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: switch (copied) {
      true => 'SNI скопирован',
      false => 'Не удалось скопировать SNI. Повторить',
      null => 'Скопировать SNI',
    },
    icon: Icon(switch (copied) {
      true => Icons.check,
      false => Icons.refresh,
      null => Icons.copy_outlined,
    }),
    onPressed: () async {
      try {
        await Clipboard.setData(ClipboardData(text: widget.name));
        if (mounted) setState(() => copied = true);
      } on PlatformException {
        if (mounted) setState(() => copied = false);
      }
    },
  );
}

String _endpoint(Profile profile, Uri uri) {
  final host = profile.server;
  if (!Profile.validServerName(host) || _containsCredential(uri, host)) {
    return 'Некорректный адрес';
  }
  final address = host.contains(':') ? '[$host]' : host;
  return '$address:${profile.port}';
}

class MobileProfileInfo extends StatelessWidget {
  const MobileProfileInfo({
    super.key,
    required this.profile,
    this.showFullSni = false,
  });
  final bool showFullSni;
  final Profile profile;

  @override
  Widget build(BuildContext context) {
    final uri = Uri.parse(profile.uri);
    final name = profile.sni;
    final server = profile.server;
    final subtitle = switch (name) {
      ''
          when Profile.validServerName(server) &&
              !_containsCredential(uri, server) =>
        server,
      '' => 'Некорректный адрес',
      _ when _containsCredential(uri, name) => 'Имя скрыто',
      _ when InternetAddress.tryParse(name) != null => 'TLS · $name',
      _ => 'SNI · $name',
    };
    final wrapSni = showFullSni && name.isNotEmpty;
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
          subtitle,
          maxLines: wrapSni ? null : 2,
          overflow: wrapSni ? TextOverflow.clip : TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            fontFamily: 'ArenaMono',
          ),
        ),
      ],
    );
  }
}

/// A separate tap target on Home. Reading SNI or XHTTP Host should never
/// implicitly select a server or restart an active VPN.
class HomeProfileInfoButton extends StatelessWidget {
  const HomeProfileInfoButton({super.key, required this.profile, this.number});

  final Profile profile;
  final int? number;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: number == null
        ? 'Параметры выбранного сервера'
        : 'Параметры сервера №$number',
    style: IconButton.styleFrom(minimumSize: const Size.square(48)),
    icon: Icon(
      Icons.info_outline_rounded,
      size: 20,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
    onPressed: () => showProfileInfo(context, profile),
  );
}

Future<bool?> showProfileInfo(
  BuildContext context,
  Profile profile, {
  VelumClient? picker,
}) {
  final uri = Uri.parse(profile.uri);
  final name = profile.sni;
  final sni = switch (name) {
    '' => _defaultTlsName(uri),
    _ when _containsCredential(uri, name) => '',
    _ => name,
  };
  final ip = sni.isNotEmpty && InternetAddress.tryParse(sni) != null;
  var sniLabel = 'SNI из профиля';
  if (ip) {
    sniLabel = 'IP-адрес для TLS';
  } else if (name.isEmpty && sni.isNotEmpty) {
    sniLabel = 'SNI из адреса сервера';
  }
  final xhttp =
      uri.scheme == 'vless' &&
      const {'xhttp', 'splithttp'}.contains(uri.queryParameters['type']);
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
              _displayTitle(uri, profile.name),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            for (final (label, text) in [
              ('Протокол и транспорт', mobileTransport(profile, details: true)),
              ('Адрес сервера', _endpoint(profile, uri)),
              if (!profile.wireGuard)
                (
                  sniLabel,
                  sni.isEmpty ? 'Отдельное имя не задано или некорректно' : sni,
                ),
              // Keep quick switching focused on the endpoint and SNI.
              // Show the routing authority only in the full details sheet.
              if (xhttp && picker == null)
                ('Host / :authority', _authority(uri, sni)),
            ]) ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                  if (label == sniLabel && sni.isNotEmpty && !ip) _CopySni(sni),
                ],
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
