import 'dart:convert';

import 'models.dart' show Profile;

const _rootFields = {'version', 'servers', 'bytes_used', 'bytes_remaining'};
const _serverFields = {
  'id',
  'remarks',
  'server',
  'server_port',
  'method',
  'password',
  'plugin',
  'plugin_opts',
};
final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _invalidText = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u2028\u2029\ud800-\udfff]',
  unicode: true,
);

/// Convert a duplicate-checked SIP008 document to independent SIP002 links.
/// Unknown extensions can change connection semantics, so fail the whole feed.
List<String> sip008Links(Map<String, dynamic> root, {required int limit}) {
  final servers = root['servers'];
  final used = root['bytes_used'];
  final remaining = root['bytes_remaining'];
  if (!root.keys.every(_rootFields.contains) ||
      root['version'] is! int ||
      root['version'] != 1 ||
      servers is! List ||
      root.containsKey('bytes_used') && (used is! int || used < 0) ||
      root.containsKey('bytes_remaining') &&
          (used == null || remaining is! int || remaining < 0)) {
    throw const FormatException(
      'Проверьте версию и поля подписки. Поддерживается SIP008 версии 1 без расширений.',
    );
  }
  if (servers.isEmpty || servers.length > limit) {
    throw FormatException('Допустимо от 1 до $limit профилей.');
  }
  final ids = <String>{};
  final links = <String>[];
  for (final (index, row) in servers.indexed) {
    try {
      links.add(_link(row as Map<String, dynamic>, ids));
    } catch (_) {
      // Type, URI and Base64 errors may contain credentials or server data.
      throw FormatException(
        'Импорт отменён. Сервер SIP008 ${index + 1} из ${servers.length} '
        'содержит неверные или неподдерживаемые настройки. '
        'Поддерживается Shadowsocks AEAD без плагинов.',
      );
    }
  }
  return links;
}

String _link(Map<String, dynamic> row, Set<String> ids) {
  final id = (row['id'] as String).toLowerCase();
  final name = row['remarks'] as String;
  final password = row['password'] as String;
  final port = row['server_port'] as int;
  var host = row['server'] as String;
  if (host.startsWith('[') && host.endsWith(']') && host.contains(':')) {
    host = host.substring(1, host.length - 1);
  }
  // A malformed IPv4 literal can otherwise pass as a string of DNS labels.
  if (RegExp(r'^[0-9.]+$').hasMatch(host)) Uri.parseIPv4Address(host);
  if (!row.keys.every(_serverFields.contains) ||
      row.containsKey('plugin') && row['plugin'] != '' ||
      row.containsKey('plugin_opts') && row['plugin_opts'] != '' ||
      !_uuid.hasMatch(id) ||
      !ids.add(id) ||
      name.length > 200 ||
      _invalidText.hasMatch(name) ||
      password.isEmpty ||
      password.length > 16384 ||
      _invalidText.hasMatch(password) ||
      !Profile.validServerName(host) ||
      port < 1 ||
      port > 65535) {
    throw const FormatException();
  }
  return Uri(
    scheme: 'ss',
    userInfo: _userInfo(row['method'] as String, password),
    host: host,
    port: port,
    fragment: name.trim().isEmpty ? null : Uri.encodeComponent(name),
  ).toString();
}

String _userInfo(String method, String password) {
  const aead = {
    'aes-128-gcm',
    'aes-192-gcm',
    'aes-256-gcm',
    'chacha20-ietf-poly1305',
    'xchacha20-ietf-poly1305',
  };
  if (aead.contains(method)) {
    return base64Url
        .encode(utf8.encode('$method:$password'))
        .replaceAll('=', '');
  }

  // SIP002 requires percent-encoded credentials for AEAD-2022. sing-box
  // expects standard padded Base64 and accepts identity keys only with AES.
  const keySizes = {
    '2022-blake3-aes-128-gcm': 16,
    '2022-blake3-aes-256-gcm': 32,
    '2022-blake3-chacha20-poly1305': 32,
  };
  final size = keySizes[method];
  if (size == null ||
      method == '2022-blake3-chacha20-poly1305' && password.contains(':')) {
    throw const FormatException();
  }
  for (final value in password.split(':')) {
    final bytes = base64.decode(value);
    if (bytes.length != size || base64.encode(bytes) != value) {
      throw const FormatException();
    }
  }
  return '$method:${Uri.encodeComponent(password)}';
}
