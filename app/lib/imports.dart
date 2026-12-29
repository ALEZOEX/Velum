import 'dart:convert';

import 'models.dart';
import 'route_profiles.dart';
import 'sip008.dart';
import 'subscription_base64.dart';
import 'subscription_metadata.dart';
import 'subscription_routing.dart';
import 'subscription_xray_rules.dart';
import 'xray_subscription.dart';

const maxImportBytes = 1024 * 1024;
// Full feeds can repeat the provider's routing table for every node.
const maxFullXrayBytes = 8 * maxImportBytes;
const maxProfiles = 500;

// Uri.tryParse may percent-encode subsequent rows into the path of a
// leading HTTPS link. A list must never become a subscription request.
Uri? singleImportUri(String payload) =>
    subscriptionLineBreaks.hasMatch(payload) ? null : Uri.tryParse(payload);

// A labelled HTTPS proxy with an explicit port is a local profile.
// The preview and the actual import must agree on when a request is made.
Uri? subscriptionSource(String payload) {
  final uri = singleImportUri(payload);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      (hasProfilePort(payload, uri) && uri.fragment.isNotEmpty)) {
    return null;
  }
  return uri;
}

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
      } catch (_) {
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

String _profileName(Uri uri, String fallback) {
  if (uri.fragment.isEmpty) return fallback;
  try {
    return Uri.decodeComponent(uri.fragment);
  } catch (_) {
    return uri.fragment;
  }
}

Profile parseProfile(
  String input, {
  String? subscriptionId,
  bool retainLegacy = false,
}) {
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
      if (!uri.hasAuthority) throw const FormatException();
      raw = 'vmess://${raw.substring(8)}';
      final data = decodeVmessJson(
        raw,
        retainLegacy: retainLegacy && !uri.hasFragment,
      );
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
        _profileName(uri, name),
        id: _profileId(raw, subscriptionId),
        subscriptionId: subscriptionId,
      );
    } catch (_) {
      throw const FormatException('Некорректная VMess Base64 JSON-ссылка.');
    }
  }
  if (uri.scheme == 'ss' &&
      !uri.hasPort &&
      !raw.split('#').first.contains('@')) {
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
      !hasProfilePort(raw, uri) ||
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
  // Only HTTP(S) links with an explicit default port reach this branch.
  // Do not mistake unrelated URL parameters for supported proxy settings.
  if (!uri.hasPort && uri.hasQuery) {
    const aliases = {'sni', 'servername', 'server_name', 'peer'};
    try {
      for (final entry in uri.queryParametersAll.entries) {
        final key = entry.key;
        final supported = uri.scheme == 'https'
            ? aliases.contains(key.toLowerCase())
            : key == 'sni';
        if (entry.value.length != 1 || !supported) {
          throw const FormatException();
        }
      }
    } catch (_) {
      throw const FormatException('Неподдерживаемые параметры HTTP-прокси.');
    }
  }
  if (uri.scheme == 'vmess' &&
      !RegExp(r'^[0-9a-fA-F]{32}$')
          .hasMatch(uri.userInfo.replaceAll('-', ''))) {
    throw const FormatException('Некорректный UUID VMess.');
  }
  return Profile(
    raw,
    _profileName(uri, uri.host),
    id: _profileId(raw, subscriptionId),
    subscriptionId: subscriptionId,
  );
}

class SubscriptionImport {
  const SubscriptionImport(
    this.profiles,
    this.received,
    this.keepLabels,
    this.format, {
    this.preamble = const {},
    this.autoGroups = 0,
    this.autoTransports = const {},
    this.autoTitle = '',
    this.routing,
    this.unsupportedRouting = false,
  });
  final Map<String, String> preamble;
  final int autoGroups;
  final Set<String> autoTransports;
  final String autoTitle;
  final RouteProfile? routing;
  final bool unsupportedRouting;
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

/// An explicit, local extraction. Neither the provider's raw JSON nor its
/// balancers, DNS, listeners or policy can be handed to the network engine.
final class XrayServerFile extends SubscriptionImport {
  XrayServerFile._(SubscriptionImport feed)
    : super(
        List.unmodifiable(feed.profiles),
        feed.received,
        true,
        SubscriptionFormat.xray,
      );

  factory XrayServerFile.parse(String text) =>
      XrayServerFile._(parseSubscription(text, fullXray: true));
}

List<Profile> parseSubscriptionBody(String input, {String? subscriptionId}) =>
    parseSubscription(input, subscriptionId: subscriptionId).profiles;

// Only frame the documents. The JSON decoder validates each complete slice,
// including bracket matching, escapes and repeated fields.
int _jsonDocumentEnd(String payload, int start) {
  var depth = 0;
  var quoted = false;
  var structural = 0;
  for (var i = start; i < payload.length; i++) {
    final char = payload[i];
    if (quoted && char == '\\') {
      i++; // Skip an escaped quote or backslash.
    } else if (char == '"') {
      quoted = !quoted;
    } else if (!quoted) {
      // Bound the object graph before handing larger feeds to jsonDecode.
      if (char == '[' || char == '{') depth++;
      if (depth > 64 ||
          ((char == '[' || char == '{' || char == ',') &&
              ++structural > 250000)) {
        throw const FormatException('Слишком сложная структура JSON.');
      }
      if (char == ']' || char == '}') {
        depth--;
        if (depth == 0) return i + 1;
      }
    }
  }
  return payload.length;
}

Object? _decodeJsonFeed(List<String> sections) {
  const malformed = FormatException('Подписка содержит повреждённый JSON.');
  // Independently encoded documents may each carry a leading UTF-8 BOM.
  final separator = RegExp(r'[ \t]*[\r\n][ \t\r\n]*(?:\uFEFF[ \t\r\n]*)?');
  final rows = <Object?>[];
  for (final payload in sections) {
    if (!_isJson(payload)) throw malformed;
    var start = 0;
    while (true) {
      if (payload[start] != '[' && payload[start] != '{') throw malformed;
      final end = _jsonDocumentEnd(payload, start);
      final decoded = decodeSubscriptionJson(payload.substring(start, end));
      if (sections.length == 1 && start == 0 && end == payload.length) {
        return decoded;
      }

      // Validate all Xray groups together so reused tags remain distinct.
      final batch = decoded is List ? decoded : [decoded];
      if (batch.isEmpty) throw malformed;
      if (rows.length + batch.length > maxProfiles) {
        throw const FormatException('Допустимо от 1 до 500 профилей.');
      }
      rows.addAll(batch);
      if (end == payload.length) break;
      final match = separator.matchAsPrefix(payload, end);
      if (match == null || match.end == payload.length) throw malformed;
      start = match.end;
    }
  }
  return rows;
}

SubscriptionImport parseSubscription(
  String input, {
  String? subscriptionId,
  bool fullXray = false,
  bool detectXray = false,
}) {
  // An HTTPS response can already contain the complete Xray document.
  // Its format is independent of permission to change the request URL.
  // Paste, file and deep-link imports keep their original strict parser.
  final limit = fullXray || detectXray ? maxFullXrayBytes : maxImportBytes;
  final bytes = utf8.encode(input).length;
  if (bytes > limit) {
    throw FormatException('Подписка больше ${limit ~/ maxImportBytes} МБ.');
  }
  final large = bytes > maxImportBytes;
  final payload = fullXray || large ? input.trim() : unwrapImport(input);
  const missingJson = FormatException(
    'Провайдер не вернул JSON Xray. Проверьте поддержку полного списка.',
  );
  // The provider can wrap either HTTPS representation in Base64. A user
  // selecting an Xray file still has to supply a literal JSON document.
  if (fullXray && !detectXray && !_isJson(payload)) throw missingJson;
  var autoGroups = 0;
  Set<String> autoTransports = const {};
  var autoTitle = '';
  RouteProfile? routing;
  var unsupportedRouting = false;
  final encoded = !_isJson(payload) && !payload.contains('://');
  if (large && !encoded && !_isJson(payload)) {
    throw const FormatException('Подписка больше 1 МБ.');
  }
  final sections = encoded
      ? decodeSubscriptionSections(payload, maxProfiles)
      : [payload.trimRight()];
  final json = _isJson(sections.first);
  if (fullXray && !json) throw missingJson;
  if (large && !json) {
    throw const FormatException('Подписка больше 1 МБ.');
  }
  final List<String> lines;
  final SubscriptionFormat format;
  if (json) {
    final decoded = _decodeJsonFeed(sections);
    final sip008 =
        decoded is Map<String, dynamic> && decoded.containsKey('servers');
    if (fullXray || (detectXray && !sip008)) {
      final result = xraySubscriptionMetadata(decoded);
      lines = result.links;
      autoGroups = result.autoGroups;
      autoTransports = result.autoTransports;
      autoTitle = result.autoTitle;
      try {
        final policy = sharedXrayRouting(decoded);
        if (policy != null) routing = immutableSubscriptionRouting(policy);
      } on FormatException {
        // A provider can legitimately offer a different policy for each
        // server. Keep usable credentials, never merge incompatible routes.
        unsupportedRouting = true;
      }
      format = encoded
          ? SubscriptionFormat.encodedXray
          : SubscriptionFormat.xray;
    } else if (sip008) {
      if (large) throw const FormatException('Подписка больше 1 МБ.');
      lines = sip008Links(decoded, limit: maxProfiles);
      format = encoded
          ? SubscriptionFormat.encodedSip008
          : SubscriptionFormat.sip008;
    } else {
      lines = xrayLinksFromJson(decoded);
      format = encoded
          ? SubscriptionFormat.encodedXray
          : SubscriptionFormat.xray;
    }
  } else {
    lines = [];
    for (final section in sections) {
      final before = lines.length;
      lines.addAll(
        section
            .split(subscriptionLineBreaks)
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty && !s.startsWith('#'))
            .take(maxProfiles + 1 - before),
      );
      if (lines.length > maxProfiles) break;
      if (sections.length > 1 && (before == lines.length || _isJson(section))) {
        throw const FormatException('Некорректная часть Base64-подписки.');
      }
    }
    format = encoded
        ? SubscriptionFormat.encodedLinks
        : SubscriptionFormat.links;
  }
  if (lines.isEmpty || lines.length > maxProfiles) {
    throw const FormatException('Допустимо от 1 до 500 профилей.');
  }
  final result = SubscriptionImport(
    <Profile>[],
    lines.length,
    json || subscriptionId != null,
    format,
    preamble: detectXray && !json ? subscriptionPreamble(sections.first) : const {},
    autoGroups: autoGroups,
    autoTransports: autoTransports,
    autoTitle: autoTitle,
    routing: routing,
    unsupportedRouting: unsupportedRouting,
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
