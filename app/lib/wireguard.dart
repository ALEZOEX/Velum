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
  const invalid = FormatException('Повреждён профиль WireGuard.');
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      !raw.startsWith('wireguard://') ||
      !uri.hasPort ||
      uri.port < 1 ||
      uri.port > 65535 ||
      InternetAddress.tryParse(uri.host) == null ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.path.length > 1 + (wireGuardLimit * 4 + 2) ~/ 3 ||
      !RegExp(r'^/[a-zA-Z0-9_-]+$').hasMatch(uri.path) ||
      raw != 'wireguard://${uri.authority}${uri.path}') {
    throw invalid;
  }
  final profile = Profile(raw, 'WireGuard · ${uri.host}');
  return profile.copyWith(id: 'wg-${profile.fingerprint}');
}

String wireGuardConfig(String raw) {
  try {
    final payload = Uri.parse(raw).path.substring(1);
    final bytes = base64Url.decode(base64Url.normalize(payload));
    if (bytes.length > wireGuardLimit ||
        base64Url.encode(bytes).replaceAll('=', '') != payload) {
      throw const FormatException();
    }
    return utf8.decode(bytes);
  } catch (_) {
    throw const FormatException('Повреждён профиль WireGuard.');
  }
}
