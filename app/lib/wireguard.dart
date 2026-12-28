import 'dart:convert';
import 'dart:io';

import 'models.dart';

const wireGuardLimit = 64 * 1024;
const wireGuardFileOnly =
    'Для WireGuard откройте «Добавить» и выберите локальный файл .conf.';
const _unsupportedOptions =
    'Velum не поддерживает команды PreUp, PostUp, PreDown, PostDown и параметр Table. '
    'Попросите у администратора совместимый .conf. Не отправляйте исходный файл или ключи.';
const wireGuardHint =
    'WireGuard · один пир с IP-адресом. DNS из файла пойдёт через туннель. '
    'Трафик Velum вне AllowedIPs блокируется. Отключите прямые правила и исключения. '
    '$_unsupportedOptions';
const wireGuardSecret =
    'Ключи WireGuard скрыты. Для замены импортируйте новый .conf.';

bool isWireGuardText(String value) => RegExp(
  r'^[ \t\uFEFF]*(?:\[(?:Interface|Peer)\]|(?:PrivateKey|PresharedKey)\s*=|wireguard://)',
  caseSensitive: false,
  multiLine: true,
).hasMatch(value);

// UTF-8 decoding normally consumes a leading BOM. It counts towards the
// WireGuard byte limit and is part of the stored URI and fingerprint.
String decodeProfileFile(List<int> bytes) {
  try {
    final text = utf8.decode(bytes);
    if (bytes case [0xef, 0xbb, 0xbf, ...] when isWireGuardText(text)) {
      return '\uFEFF$text';
    }
    return text;
  } on FormatException {
    throw const FormatException('Проверьте кодировку файла. Нужен UTF-8.');
  }
}

// Validation cannot update connection state. Only the fixed, content-free
// diagnostics from wireguardprofile.ImportBytes may reach the UI.
Map<String, dynamic> decodeWireGuardReply(int status, List<int> bytes) {
  const invalid = FormatException('Служба не подтвердила профиль WireGuard.');
  final Object? data;
  try {
    data = jsonDecode(utf8.decode(bytes));
  } on FormatException {
    throw invalid;
  }
  if (data is! Map<String, dynamic> || data.length != 1) throw invalid;
  if (status == HttpStatus.ok && data['endpoint'] is String) return data;
  const invalidConfig =
      'Проверьте WireGuard .conf: один Interface и один Peer, ключи, Address и AllowedIPs. Команды и дополнительные параметры запрещены';
  const knownErrors = {
    invalidConfig,
    'Для Endpoint WireGuard нужен IP-адрес вне служебной сети Velum и порт',
    'Укажите один DNS-сервер внутри AllowedIPs. Его адрес не должен совпадать с Address или Endpoint',
  };
  final error = data['error'];
  if (status == HttpStatus.badRequest &&
      error is String &&
      knownErrors.contains(error)) {
    if (error == invalidConfig) {
      throw const FormatException(
        'Профиль не добавлен. Проверьте секции [Interface] и [Peer] '
        '(по одной), ключи, Address и AllowedIPs. $_unsupportedOptions',
      );
    }
    throw FormatException(error);
  }
  throw invalid;
}

// Never accept the internal credential envelope as a share link. Only the
// storage reader and the local validation response call this parser.
Profile storedWireGuard(String raw) {
  final envelope = _readWireGuard(raw);
  final profile = Profile(raw, 'WireGuard · ${envelope.host}');
  return profile.copyWith(id: 'wg-${profile.fingerprint}');
}

String wireGuardConfig(String raw) => _readWireGuard(raw).config;

// Check the identity shown by the UI before storing or loading a profile.
// The core remains responsible for complete directive and key validation.
final _endpoint = RegExp(
  r'^(?:\[([a-fA-F0-9:.]+)\]|([0-9.]+))[ \t]*:[ \t]*([0-9]{1,5})$',
);

bool _matchesPeer(String config, InternetAddress address, int port) {
  var interfaceSeen = false;
  var peerSeen = false;
  var matched = false;
  // Only LF separates lines. Unicode line separators inside UTF-8 comments
  // must not introduce directives.
  for (final raw in config.split('\n')) {
    final comment = raw.indexOf('#');
    final line = (comment < 0 ? raw : raw.substring(0, comment)).trim();
    if (line.isEmpty) continue;
    if (!interfaceSeen) {
      if (line.toLowerCase() != '[interface]') return false;
      interfaceSeen = true;
      continue;
    }
    if (line.startsWith('[')) {
      if (peerSeen || line.toLowerCase() != '[peer]') return false;
      peerSeen = true;
      continue;
    }
    final equals = line.indexOf('=');
    if (equals < 1) return false;
    if (line.substring(0, equals).trimRight().toLowerCase() != 'endpoint') {
      continue;
    }
    if (!peerSeen || matched) return false;
    final endpoint = _endpoint.firstMatch(
      line.substring(equals + 1).trimLeft(),
    );
    if (endpoint == null || int.parse(endpoint[3]!) != port) return false;
    final host = endpoint[address.type == InternetAddressType.IPv6 ? 1 : 2];
    if (host == null || InternetAddress.tryParse(host) != address) return false;
    matched = true;
  }
  return matched;
}

// Go Decode compares the stored authority byte for byte with Profile.Authority.
// Only the original .conf may use an expanded IP or a zero-padded port.
String _authority(InternetAddress address, int port) {
  final bytes = address.rawAddress;
  var host = InternetAddress.fromRawAddress(bytes).address;
  if (address.type == InternetAddressType.IPv6) {
    // Some platforms print IPv4-compatible IPv6 with a dotted suffix.
    // Go netip keeps these addresses hexadecimal.
    if (host.contains('.') && bytes.take(12).every((byte) => byte == 0)) {
      final high = (bytes[12] << 8) | bytes[13];
      final low = (bytes[14] << 8) | bytes[15];
      host = high == 0
          ? '::${low.toRadixString(16)}'
          : '::${high.toRadixString(16)}:${low.toRadixString(16)}';
    }
    host = '[$host]';
  }
  return '$host:$port';
}

// Storage and backup restore must accept the same envelope.
({String host, String config}) _readWireGuard(String raw) {
  const invalid = FormatException('Повреждён профиль WireGuard.');
  try {
    final uri = Uri.parse(raw);
    if (!raw.startsWith('wireguard://') ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.host.contains('%') ||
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
    final address = InternetAddress.tryParse(uri.host);
    final config = decodeProfileFile(bytes);
    if (address == null ||
        uri.authority != _authority(address, uri.port) ||
        !_matchesPeer(config, address, uri.port)) {
      throw invalid;
    }
    return (host: uri.host, config: config);
  } on FormatException {
    // URI and decoder exceptions can contain the original input as source.
    throw invalid;
  }
}
