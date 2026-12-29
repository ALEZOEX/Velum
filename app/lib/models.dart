import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'android_source_apps.dart';
import 'route_profiles.dart';
import 'source_app_policy.dart';
import 'subscription_agent.dart';

final _unsafeAutoTitle = RegExp(
  r'[^\p{L}\p{M}\p{N} |()+–—-]|[a-zA-Z0-9_-]{24,}|[0-9a-fA-F]{16,}',
  unicode: true,
);

String safeAutoTitle(Object? value) {
  if (value is! String || value.length > 80 ||
      _unsafeAutoTitle.hasMatch(value) || sensitiveSubscriptionText(value)) {
    return '';
  }
  return value.trim();
}

const _sniKeys = {'sni', 'servername', 'server_name', 'peer'};

/// URI escaping and field order may change between link and JSON feeds.
/// Preserve every unique value and the provider label, and keep an exact
/// byte identity instead if the query could have multiple interpretations.
(String, String)? vlessSubscriptionIdentity(
  String raw, {
  bool compareXrayDefaults = false,
}) {
  if (!raw.startsWith('vless://')) return null;
  try {
    final uri = Uri.parse(raw);
    if (!uri.hasQuery || uri.query.contains(';')) return null;
    final fields = uri.queryParametersAll;
    if (fields.isEmpty ||
        fields.length != uri.query.split('&').length ||
        fields.entries.any((e) => e.key.isEmpty || e.value.length != 1)) {
      return null;
    }
    // Xray emits explicit TCP and encryption defaults but omits an inert
    // TCP header. Match the shared Go parser only during feed comparison.
    // Saved identities and the URI sent to the core keep their exact fields.
    final values = fields.map((key, items) => MapEntry(key, items.single));
    if (compareXrayDefaults) {
      // daemon/profile/sni.go accepts these ASCII names. Keep the exact TLS
      // value and refuse to transfer state between competing aliases.
      final aliases = fields.keys.where((key) =>
          _sniKeys.contains(key.toLowerCase()) &&
          key.codeUnits.every((c) => c < 128));
      if (aliases.length > 1) return null;
      final alias = aliases.firstOrNull;
      if (alias != null && alias != 'sni') {
        final name = values.remove(alias)!;
        if (!Profile.validServerName(name)) return null;
        values['sni'] = name;
      }
      if (values['flow'] == '') values.remove('flow');
      if (values['encryption'] == 'none') values.remove('encryption');
      final type = values['type'];
      if (type == null || type == 'tcp') {
        values.remove('type');
        if (values['headerType'] == 'none') values.remove('headerType');
      } else if (type == 'xhttp') {
        // Both platforms use XHTTPProfile.streamSettings in daemon/profile.
        final mode = values['mode'];
        final path = values['path'];
        if (mode == '' || mode == 'auto') values.remove('mode');
        if (path == '' || path == '/') values.remove('path');
        if (values['host'] == '') values.remove('host');
      }
    }
    final names = values.keys.toList()..sort();
    final key = jsonEncode([
      raw.split('?').first,
      for (final name in names) [name, values[name]],
    ]);
    return (key, Uri.decodeComponent(uri.fragment));
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}

// Only legacy VMess links encode the entire configuration in the authority.
// UUID@host links use regular URI fields, including bracketed IPv6 hosts.
bool isVmessJson(Uri parsed) =>
    parsed.scheme == 'vmess' && parsed.userInfo.isEmpty;

// For displaying a legacy profile only. Import and export must still reject
// invalid or ambiguous fields via decodeVmessJson.
Map<String, dynamic>? displayVmessFields(String raw, Uri parsed) {
  if (!isVmessJson(parsed)) return null;
  try {
    return decodeVmessJson(raw);
  } on FormatException {
    return null;
  }
}

// Base64 is case-sensitive, so never read this payload through Uri.host.
// The core treats a trailing fragment as a separate display label.
Map<String, dynamic> decodeVmessJson(String raw, {bool retainLegacy = false}) {
  try {
    final body = raw.substring(8).split('#').first;
    final decoded = utf8.decode(base64.decode(base64.normalize(body)));
    // Export edits ps and re-encodes this map. Never collapse repeated keys
    // (especially SNI) that the core would reject on the original link.
    var duplicates = 0;
    final fields = jsonDecode(
      decoded,
      reviver: (key, value) {
        if (key is String) duplicates++;
        if (value is Map) duplicates -= value.length;
        return value;
      },
    ) as Map<String, dynamic>;
    // Older builds stored links before checking them. Let users open that
    // file and remove bad entries, without accepting or exporting them anew.
    const disabled = [null, false, 0, '0', 'false'];
    if (!retainLegacy &&
        (duplicates != 0 || !disabled.contains(fields['allowInsecure']))) {
      throw const FormatException();
    }
    return fields;
  } catch (_) {
    throw const FormatException('Некорректная VMess Base64 JSON-ссылка.');
  }
}

// Uri.hasPort loses explicit :80 (HTTP) and :443 (HTTPS). The core requires
// an explicit port. Never infer one from a path, query or display label.
bool hasProfilePort(String raw, Uri uri) =>
    uri.hasPort ||
    (uri.scheme == 'http' || uri.scheme == 'https') &&
        (uri.path.isEmpty || uri.path == '/') &&
        RegExp(
          r'^https?://[^/?#\\\s]+:[0-9]+(?:[/?#]|$)',
          caseSensitive: false,
        ).hasMatch(raw);

String profileIdentity(String value) {
  final uri = Uri.tryParse(value);
  if (uri != null && isVmessJson(uri)) return value.split('#').first;
  return uri == null ? value : uri.replace(fragment: '').toString();
}

String stableId(String value) {
  var hash = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  final mask = (BigInt.one << 64) - BigInt.one;
  for (final byte in utf8.encode(value)) {
    hash = ((hash ^ BigInt.from(byte)) * prime) & mask;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

enum _ProbeTransport { tcp, udp, malformed }

class Profile {
  const Profile(
    this.uri,
    this.name, {
    this.id = '',
    this.subscriptionId,
    this.favorite = false,
    this.latencyMs,
    this.lastChecked,
    this.customName = false,
    this.providerSuffix,
  });
  final String uri;
  final String name;
  final String id;
  final String? subscriptionId;
  final bool favorite;
  final int? latencyMs;
  final DateTime? lastChecked;
  final bool customName;
  // While the service still uses the original URI, remember the provider's
  // raw label, including '#' (empty string means the fragment was removed).
  final String? providerSuffix;
  String get providerUri =>
      providerSuffix == null ? uri : '${uri.split('#').first}$providerSuffix';

  String get rawProviderDigest =>
      sha256.convert(utf8.encode(providerUri)).toString();

  String get providerDigest => _providerDigest(false);

  // The provider may switch between VLESS links and JSON on the same URL.
  // Keep the label, credentials, SNI and every non-default transport option.
  String get hiddenProviderDigest => _providerDigest(true);

  String _providerDigest(bool defaults) {
    final identity = vlessSubscriptionIdentity(
      providerUri,
      compareXrayDefaults: defaults,
    );
    if (identity == null) return rawProviderDigest;
    final (fields, name) = identity;
    return sha256.convert(utf8.encode(jsonEncode([fields, name]))).toString();
  }

  // Matches the first eight SHA-256 bytes returned by the VPN service.
  String get fingerprint =>
      sha256.convert(utf8.encode(uri)).toString().substring(0, 16);
  bool get wireGuard => uri.startsWith('wireguard://');
  // A full subscription may repaint once per completed probe. Cache by
  // immutable row so replaced credentials are never retained by this lookup.
  static final _probeTypes = Expando<_ProbeTransport>();
  _ProbeTransport get _probeType => _probeTypes[this] ??= _transport();
  bool get tcpProbeSupported => _probeType == _ProbeTransport.tcp;
  bool get proxyCheckSupported =>
      !wireGuard && _probeType != _ProbeTransport.malformed;

  _ProbeTransport _transport() {
    final parsed = Uri.tryParse(uri);
    if (parsed == null) return _ProbeTransport.malformed;
    if (const {'wireguard', 'hy2', 'hysteria2'}.contains(parsed.scheme)) {
      return _ProbeTransport.udp;
    }
    if (parsed.scheme != 'vless') return _ProbeTransport.tcp;
    // Match XHTTPProfile.Network. Only a single TLS ALPN h3 uses QUIC.
    try {
      final fields = parsed.queryParametersAll;
      if (fields.values.any((values) => values.length > 1)) {
        return _ProbeTransport.malformed;
      }
      final type = fields['type']?.first;
      final quic = (type == 'xhttp' || type == 'splithttp') &&
          fields['security']?.first == 'tls' &&
          fields['alpn']?.first == 'h3';
      return quic ? _ProbeTransport.udp : _ProbeTransport.tcp;
    } on FormatException {
      return _ProbeTransport.malformed;
    }
  }

  String get protocol => protocolLabel(Uri.parse(uri).scheme);

  static String protocolLabel(String scheme) =>
      (scheme == 'hy2' ? 'hysteria2' : scheme).toUpperCase();

  // Show only an explicit TLS name. The endpoint and HTTP Host need not
  // match it. Preserve the original URI for the core's protocol checks.
  String get sni {
    try {
      final parsed = Uri.parse(uri);
      return explicitSni(parsed, displayVmessFields(uri, parsed));
    } catch (_) {
      return '';
    }
  }

  static String explicitSni(Uri parsed, Map<String, dynamic>? vmessFields) {
    try {
      if (!const {
        'vless',
        'vmess',
        'trojan',
        'hy2',
        'hysteria2',
        'https',
      }.contains(parsed.scheme)) {
        return '';
      }
      final vmess = isVmessJson(parsed);
      final Map<String, dynamic> fields = vmess
          ? vmessFields ?? const {}
          : parsed.queryParametersAll;
      final explicit = <String, String>{};
      final peers = <String, String>{};
      for (final entry in fields.entries) {
        final key = entry.key.toLowerCase();
        if (!_sniKeys.contains(key)) {
          continue;
        }
        final value = vmess
            ? entry.value
            : (entry.value as List<String>).single;
        if (value is! String) return '';
        if (value.isEmpty) continue;
        (key == 'peer' ? peers : explicit)[value.toLowerCase()] = value;
      }
      final values = explicit.isEmpty ? peers : explicit;
      if (values.length != 1) return '';
      final name = values.values.single;
      return validServerName(name) ? name : '';
    } catch (_) {
      return '';
    }
  }

  static bool validServerName(String name) {
    if (name.length > 254 || name.contains('%')) return false;
    if (name.contains(':')) {
      try {
        Uri.parseIPv6Address(name);
        return true;
      } on FormatException {
        return false;
      }
    }
    final label = RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$');
    final host = name.endsWith('.') ? name.substring(0, name.length - 1) : name;
    return host.length <= 253 && host.split('.').every(label.hasMatch);
  }

  static String serverLabel(Uri parsed, Map<String, dynamic>? vmess) {
    if (!isVmessJson(parsed)) return parsed.host;
    final address = vmess?['add'];
    return address is String ? address : '';
  }

  static int portNumber(String raw, Uri parsed, Map<String, dynamic>? vmess) {
    if (isVmessJson(parsed)) return int.tryParse('${vmess?['port']}') ?? 0;
    return hasProfilePort(raw, parsed) ? parsed.port : 0;
  }

  String get server {
    final parsed = Uri.parse(uri);
    return serverLabel(parsed, displayVmessFields(uri, parsed));
  }

  int get port {
    final parsed = Uri.parse(uri);
    return portNumber(uri, parsed, displayVmessFields(uri, parsed));
  }

  Profile copyWith({
    String? uri,
    String? name,
    String? id,
    String? subscriptionId,
    bool? favorite,
    int? latencyMs,
    bool clearLatency = false,
    DateTime? lastChecked,
    bool? customName,
    String? providerSuffix,
  }) => Profile(
    uri ?? this.uri,
    name ?? this.name,
    id: id ?? this.id,
    subscriptionId: subscriptionId ?? this.subscriptionId,
    favorite: favorite ?? this.favorite,
    latencyMs: clearLatency ? null : latencyMs ?? this.latencyMs,
    lastChecked: lastChecked ?? this.lastChecked,
    customName: customName ?? this.customName,
    providerSuffix: providerSuffix ?? this.providerSuffix,
  );
  Map<String, dynamic> toJson() => {
    'uri': uri,
    'name': name,
    'id': id,
    'subscriptionId': subscriptionId,
    'favorite': favorite,
    'latencyMs': latencyMs,
    'lastChecked': lastChecked?.toIso8601String(),
    'customName': customName,
    if (providerSuffix != null) 'providerSuffix': providerSuffix,
  };
}

/// A closed set so the UI never displays the response body or raw headers.
enum SubscriptionFormat {
  links('Ссылки'),
  encodedLinks('Ссылки в Base64'),
  xray('JSON Xray'),
  encodedXray('JSON Xray в Base64'),
  sip008('JSON SIP008'),
  encodedSip008('JSON SIP008 в Base64');

  const SubscriptionFormat(this.label);
  final String label;

  bool get isXray => this == xray || this == encodedXray;
}

/// Aggregates of the rejected refresh, separate from the last successful import.
/// Never persist the declined URLs, headers, server names or payload.
class DeclinedReply {
  const DeclinedReply({
    required this.received,
    required this.imported,
    this.hidden = 0,
    required this.format,
  });

  final int received;
  final int imported;
  final int hidden;
  final SubscriptionFormat format;

  // Keep old, text-only warnings readable after upgrade. Reject unrelated
  // errors and inconsistent counters instead of showing a stale summary.
  static ({int after, int before})? change(Object? error) {
    if (error is! String) return null;
    final match = RegExp(
      r'^(?:Автообновление|Обновление) получило меньше серверов \((\d{1,3}) вместо (\d{1,3})\)\. Проверьте ответ подписки\.$',
    ).firstMatch(error);
    if (match == null) return null;
    return (after: int.parse(match[1]!), before: int.parse(match[2]!));
  }

  String get summary =>
      'Отклонённый ответ · ${format.label}\n'
      'Распознано $received · Дубликаты ${received - imported - hidden}'
      '${hidden > 0 ? ' · Скрыто $hidden' : ''} · К импорту $imported';

  Map<String, Object> toJson() => {
    'received': received,
    'imported': imported,
    if (hidden > 0) 'hidden': hidden,
    'format': format.name,
  };
}

class Subscription {
  static const defaultUserAgent = 'Velum/0.2';

  const Subscription({
    required this.id,
    required this.url,
    required this.title,
    this.userAgent = defaultUserAgent,
    this.fullXray = false,
    this.originalOnly = false,
    this.autoTransports = const {},
    this._autoTitle = '',
    this.suggestedRouting,
    this.routingNotice,
    this.approvedRouting,
    this.sourceApps = const SourceAppPolicy.provider(),
    this.androidApps = const AndroidSourceApps.inherit(),
    this.unsupportedRouting = false,
    this.hiddenServers = const {},
    this.autoUpdate = false,
    this.intervalMinutes = 360,
    this.lastUpdated,
    this.upload,
    this.download,
    this.total,
    this.expires,
    this.error = '',
    this.declinedReply,
    this.importSummary = '',
    this.importFormat,
    this.supportUrl,
    this.webpageUrl,
    this.announceText,
  });
  final String id;
  final String url;
  final String title;
  final String userAgent;
  final bool fullXray;
  final bool originalOnly;
  final Set<String> autoTransports;
  final String _autoTitle;
  String get autoTitle => autoTransports.isEmpty ? '' : safeAutoTitle(_autoTitle);
  final RouteProfile? suggestedRouting;
  // A fixed explanation from the last import. Do not persist header content
  // or show an old message after a later response without routing.
  final String? routingNotice;
  final RouteProfile? approvedRouting;
  final SourceAppPolicy sourceApps;
  final AndroidSourceApps androidApps;
  final bool unsupportedRouting;
  final Set<String> hiddenServers;
  final bool autoUpdate;
  final int intervalMinutes;
  final DateTime? lastUpdated;
  final int? upload;
  final int? download;
  final int? total;
  final DateTime? expires;
  final String error;
  final DeclinedReply? declinedReply;
  final String importSummary;
  final SubscriptionFormat? importFormat;
  final String? supportUrl;
  final String? webpageUrl;
  final String? announceText;
  int? get usedBytes {
    final sent = upload;
    final received = download;
    // Missing, invalid or overflowing counters cannot prove available quota.
    if (sent == null ||
        received == null ||
        sent < 0 ||
        received < 0 ||
        sent > 0x7fffffffffffffff - received) {
      return null;
    }
    return sent + received;
  }

  Subscription copyWith({
    String? title,
    String? userAgent,
    bool? fullXray,
    bool? originalOnly,
    Set<String>? autoTransports,
    String? autoTitle,
    RouteProfile? suggestedRouting,
    String? routingNotice,
    bool replaceSuggestion = false,
    bool? unsupportedRouting,
    RouteProfile? approvedRouting,
    bool replaceApproval = false,
    SourceAppPolicy? sourceApps,
    AndroidSourceApps? androidApps,
    Set<String>? hiddenServers,
    bool? autoUpdate,
    int? intervalMinutes,
    DateTime? lastUpdated,
    bool replaceUserInfo = false,
    int? upload,
    int? download,
    int? total,
    DateTime? expires,
    String? error,
    DeclinedReply? declinedReply,
    String? importSummary,
    SubscriptionFormat? importFormat,
    String? supportUrl,
    String? webpageUrl,
    String? announceText,
  }) => Subscription(
    id: id,
    url: url,
    title: title ?? this.title,
    userAgent: userAgent ?? this.userAgent,
    fullXray: fullXray ?? this.fullXray,
    originalOnly: originalOnly ?? this.originalOnly,
    autoTitle: autoTitle ?? this.autoTitle,
    autoTransports: autoTransports == null
        ? this.autoTransports
        : Set.unmodifiable(autoTransports),
    suggestedRouting: replaceSuggestion ? suggestedRouting : this.suggestedRouting,
    routingNotice: replaceSuggestion ? routingNotice : this.routingNotice,
    unsupportedRouting: unsupportedRouting ?? this.unsupportedRouting,
    approvedRouting: replaceApproval ? approvedRouting : this.approvedRouting,
    sourceApps: replaceApproval || this.approvedRouting == null
        ? const SourceAppPolicy.provider()
        : sourceApps ?? this.sourceApps,
    androidApps: replaceApproval || this.approvedRouting == null
        ? const AndroidSourceApps.inherit()
        : androidApps ?? this.androidApps,
    hiddenServers: hiddenServers == null
        ? this.hiddenServers
        : Set.unmodifiable(hiddenServers),
    autoUpdate: autoUpdate ?? this.autoUpdate,
    intervalMinutes: intervalMinutes ?? this.intervalMinutes,
    lastUpdated: lastUpdated ?? this.lastUpdated,
    upload: replaceUserInfo ? upload : upload ?? this.upload,
    download: replaceUserInfo ? download : download ?? this.download,
    total: replaceUserInfo ? total : total ?? this.total,
    expires: replaceUserInfo ? expires : expires ?? this.expires,
    error:
        error ??
        ((hiddenServers != null ||
                    userAgent != null && userAgent != this.userAgent ||
                    fullXray != null && fullXray != this.fullXray) &&
                DeclinedReply.change(this.error) != null
            ? ''
            : this.error),
    // A successful fetch clears the error. A later error replaces the entire
    // attempt. Changing the request identity also invalidates its diagnostics.
    declinedReply:
        error == null &&
            hiddenServers == null &&
            (userAgent == null || userAgent == this.userAgent) &&
            (fullXray == null || fullXray == this.fullXray)
        ? this.declinedReply
        : declinedReply,
    importSummary: importSummary ?? this.importSummary,
    importFormat: importFormat ?? this.importFormat,
    supportUrl: supportUrl ?? this.supportUrl,
    webpageUrl: webpageUrl ?? this.webpageUrl,
    announceText: announceText ?? this.announceText,
  );
  Map<String, dynamic> toJson({bool local = false}) => {
    'id': id,
    'url': url,
    'title': title,
    'userAgent': userAgent,
    if (fullXray) 'fullXray': true,
    if (originalOnly) 'originalOnly': true,
    if (autoTitle.isNotEmpty) 'autoTitle': autoTitle,
    if (autoTransports.isNotEmpty) 'autoTransports': autoTransports.toList(),
    if (suggestedRouting != null) 'suggestedRouting': suggestedRouting!.toJson(),
    if (approvedRouting != null) 'approvedRouting': approvedRouting!.toJson(),
    if (local &&
        approvedRouting != null &&
        sourceApps.mode != SourceAppMode.provider)
      'sourceApps': sourceApps.toJson(),
    if (local && approvedRouting != null && androidApps.custom)
      'androidAppScope': androidApps.toJson(),
    if (unsupportedRouting) 'unsupportedRouting': true,
    if (hiddenServers.isNotEmpty) 'hiddenServers': hiddenServers.toList(),
    'autoUpdate': autoUpdate,
    'intervalMinutes': intervalMinutes,
    'lastUpdated': lastUpdated?.toIso8601String(),
    'upload': upload,
    'download': download,
    'total': total,
    'expires': expires?.toIso8601String(),
    'error': error,
    if (declinedReply != null) 'declinedReply': declinedReply!.toJson(),
    if (importFormat != null) 'importFormat': importFormat!.name,
    if (importSummary.isNotEmpty) 'importSummary': importSummary,
    'supportUrl': supportUrl,
    'webpageUrl': webpageUrl,
    'announceText': announceText,
  };
}
