import 'dart:convert';

import 'models.dart';
import 'xray_subscription.dart';

const maxImportBytes = 1024 * 1024;
const maxProfiles = 500;

bool _isJson(String value) => value.startsWith('[') || value.startsWith('{');

String _profileId(String raw, String? subscriptionId) => stableId(
  subscriptionId == null ? '|${profileIdentity(raw)}' : '$subscriptionId|$raw',
);

String unwrapImport(String input) {
  var value = input.trim();
  for (var depth = 0; depth < 4; depth++) {
    if (value.length > maxImportBytes) {
      throw const FormatException('Данные больше 1 МБ.');
    }
    if (_isJson(value)) return value;
    final match = RegExp(
      r'^(?:velum|incy|happ)://(?:add|import)/(.*)$',
      dotAll: true,
      caseSensitive: false,
    ).firstMatch(value);
    if (match == null) {
      break;
    }
    value = match.group(1)!;
    if (!value.contains('://')) {
      try {
        value = Uri.decodeComponent(value);
      } on FormatException {
        throw const FormatException('Неверная кодировка deep link.');
      }
    }
  }
  if (RegExp(
    r'^(?:velum|incy|happ)://',
    caseSensitive: false,
  ).hasMatch(value)) {
    throw const FormatException(
      'Эта deep link-команда не является импортом. Используйте add/import с обычной ссылкой.',
    );
  }
  return value;
}

Profile parseProfile(String input, {String? subscriptionId}) {
  var raw = input.trim();
  if (raw.length > 16384) {
    throw const FormatException('Ссылка сервера слишком длинная.');
  }
  var uri = Uri.tryParse(raw);
  if (uri == null) {
    throw const FormatException('Некорректная ссылка сервера.');
  }
  if (isVmessJson(uri)) {
    try {
      final data = jsonDecode(
        utf8.decode(base64.decode(base64.normalize(raw.substring(8)))),
      ) as Map<String, dynamic>;
      final host = data['add'];
      final port = int.tryParse('${data['port']}');
      if (host is! String ||
          host.isEmpty ||
          data['id'] is! String ||
          port == null ||
          port < 1 ||
          port > 65535) {
        throw const FormatException();
      }
      final name = data['ps'] is String && (data['ps'] as String).isNotEmpty
          ? data['ps'] as String
          : host;
      return Profile(
        raw,
        name,
        id: _profileId(raw, subscriptionId),
        subscriptionId: subscriptionId,
      );
    } catch (_) {
      throw const FormatException('Некорректная VMess Base64 JSON-ссылка.');
    }
  }
  if (uri.scheme == 'ss' && !uri.hasPort && !raw.contains('@')) {
    try {
      final fragmentIndex = raw.indexOf('#');
      final encoded = raw.substring(
        5,
        fragmentIndex < 0 ? raw.length : fragmentIndex,
      );
      final decoded = utf8.decode(base64.decode(base64.normalize(encoded)));
      raw =
          'ss://$decoded${fragmentIndex < 0 ? '' : raw.substring(fragmentIndex)}';
      uri = Uri.parse(raw);
    } catch (_) {
      throw const FormatException('Некорректная Shadowsocks-ссылка.');
    }
  }
  if (![
        'vless',
        'vmess',
        'trojan',
        'ss',
        'hy2',
        'hysteria2',
        'socks',
        'socks5',
        'http',
        'https',
      ].contains(uri.scheme) ||
      uri.host.isEmpty ||
      !uri.hasPort ||
      uri.port < 1 ||
      uri.port > 65535) {
    throw const FormatException(
      'Поддерживаются VLESS, VMess, Trojan, Shadowsocks, Hysteria 2, SOCKS и HTTP с адресом и портом.',
    );
  }
  if (!['socks', 'socks5', 'http', 'https'].contains(uri.scheme) &&
      uri.userInfo.isEmpty) {
    throw const FormatException('В ссылке отсутствуют учётные данные.');
  }
  if (uri.scheme == 'vmess' &&
      !RegExp(r'^[0-9a-fA-F]{32}$')
          .hasMatch(uri.userInfo.replaceAll('-', ''))) {
    throw const FormatException('Некорректный UUID VMess.');
  }
  String name;
  if (uri.fragment.isEmpty) {
    name = uri.host;
  } else {
    try {
      name = Uri.decodeComponent(uri.fragment);
    } catch (_) {
      name = uri.fragment;
    }
  }
  return Profile(
    raw,
    name,
    id: _profileId(raw, subscriptionId),
    subscriptionId: subscriptionId,
  );
}

class SubscriptionImport {
  const SubscriptionImport(
    this.profiles,
    this.received,
    this.keepLabels,
    this.format,
  );
  final List<Profile> profiles;
  final int received;
  final bool keepLabels;
  final SubscriptionFormat format;

  String identity(Profile p) => keepLabels ? p.uri : profileIdentity(p.uri);

  String summary({int? imported}) {
    final count = imported ?? profiles.length;
    return 'Импортировано $count из $received. Пропущено дублей ${received - count}.';
  }
}

List<Profile> parseSubscriptionBody(String input, {String? subscriptionId}) =>
    parseSubscription(input, subscriptionId: subscriptionId).profiles;

SubscriptionImport parseSubscription(String input, {String? subscriptionId}) {
  if (utf8.encode(input).length > maxImportBytes) {
    throw const FormatException('Подписка больше 1 МБ.');
  }
  var payload = unwrapImport(input);
  final encoded = !_isJson(payload) && !payload.contains('://');
  if (encoded) {
    try {
      payload = utf8
          .decode(
            base64.decode(
              base64.normalize(payload.replaceAll(RegExp(r'\s+'), '')),
            ),
          )
          .trim();
    } catch (_) {
      throw const FormatException(
        'Ожидается список ссылок или Base64-подписка.',
      );
    }
  }
  final json = _isJson(payload);
  final lines = json
      ? xrayLinks(payload)
      : const LineSplitter()
            .convert(payload)
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty && !s.startsWith('#'))
            .toList();
  if (lines.isEmpty || lines.length > maxProfiles) {
    throw const FormatException('Допустимо от 1 до 500 профилей.');
  }
  final result = SubscriptionImport(
    <Profile>[],
    lines.length,
    json || subscriptionId != null,
    switch ((json, encoded)) {
      (true, true) => SubscriptionFormat.encodedXray,
      (true, false) => SubscriptionFormat.xray,
      (false, true) => SubscriptionFormat.encodedLinks,
      (false, false) => SubscriptionFormat.links,
    },
  );
  final identities = <String>{};
  for (final (index, line) in lines.indexed) {
    final Profile profile;
    try {
      profile = parseProfile(line, subscriptionId: subscriptionId);
    } on FormatException {
      if (lines.length == 1) rethrow;
      throw FormatException(
        'Импорт отменён. Некорректная запись ${index + 1} из ${lines.length}. '
        'Проверьте протокол и формат ссылки.',
      );
    }
    // Providers can publish several named entries for one endpoint.
    // Manual imports retain their existing label-independent identity.
    if (identities.add(result.identity(profile))) {
      result.profiles.add(
        json && subscriptionId == null
            ? profile.copyWith(id: stableId('|json|${profile.uri}'))
            : profile,
      );
    }
  }
  return result;
}
