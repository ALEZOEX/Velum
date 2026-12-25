import 'dart:convert';
import 'dart:io';

import 'models.dart';

const wireGuardLimit = 64 * 1024;
const wireGuardFileOnly =
    'Для WireGuard откройте «Добавить» и выберите локальный файл .conf.';
const wireGuardHint =
    'WireGuard · один пир с IP-адресом. DNS из файла пойдёт через туннель. '
    'Трафик Velum вне AllowedIPs блокируется. Отключите прямые правила и исключения.';
const wireGuardSecret =
    'Ключи WireGuard скрыты. Для замены импортируйте новый .conf.';

bool isWireGuardText(String value) => RegExp(
  r'^[ \t\uFEFF]*(?:\[(?:Interface|Peer)\]|(?:PrivateKey|PresharedKey)\s*=|wireguard://)',
  caseSensitive: false,
  multiLine: true,
).hasMatch(value);

// Never accept the internal credential envelope as a share link. Only the
// storage reader and the local validation response call this parser.
Profile storedWireGuard(String raw) {
  final envelope = _readWireGuard(raw);
  final profile = Profile(raw, 'WireGuard · ${envelope.host}');
  return profile.copyWith(id: 'wg-${profile.fingerprint}');
}

String wireGuardConfig(String raw) => _readWireGuard(raw).config;

// Storage and backup restore must accept the same envelope. The local core
// still checks all directives and matches Endpoint against the authority.
({String host, String config}) _readWireGuard(String raw) {
  const invalid = FormatException('Повреждён профиль WireGuard.');
  try {
    final uri = Uri.parse(raw);
    if (!raw.startsWith('wireguard://') ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.host.contains('%') ||
        InternetAddress.tryParse(uri.host) == null ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path.length > 1 + (wireGuardLimit * 4 + 2) ~/ 3 ||
        !RegExp(r'^/[a-zA-Z0-9_-]+$').hasMatch(uri.path) ||
        raw != 'wireguard://${uri.authority}${uri.path}') {
      throw invalid;
    }
    final payload = uri.path.substring(1);
    final bytes = base64Url.decode(base64Url.normalize(payload));
    if (bytes.length > wireGuardLimit ||
        base64Url.encode(bytes).replaceAll('=', '') != payload) {
      throw invalid;
    }
    var config = utf8.decode(bytes);
    if (!RegExp(
      r'^[ \t]*\[Interface\]',
      caseSensitive: false,
      multiLine: true,
    ).hasMatch(config)) {
      throw invalid;
    }
    // utf8.decode consumes the BOM. Restore it so revalidation reproduces the
    // exact URI and fingerprint stored by the original import.
    if (bytes case [0xef, 0xbb, 0xbf, ...]) {
      config = '\uFEFF$config';
    }
    return (host: uri.host, config: config);
  } on FormatException {
    // URI and decoder exceptions can contain the original input as source.
    throw invalid;
  }
}
