import 'dart:convert';

import 'package:crypto/crypto.dart';

// Only legacy VMess links encode the entire configuration in the authority.
// UUID@host links use regular URI fields, including bracketed IPv6 hosts.
bool isVmessJson(Uri parsed) =>
    parsed.scheme == 'vmess' && parsed.userInfo.isEmpty;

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
  String get providerUri => providerSuffix == null
      ? uri
      : '${uri.split('#').first}$providerSuffix';

  // Matches the first eight SHA-256 bytes returned by the VPN service.
  String get fingerprint =>
      sha256.convert(utf8.encode(uri)).toString().substring(0, 16);
  bool get wireGuard => uri.startsWith('wireguard://');
  bool get tcpProbeSupported =>
      !wireGuard && !['hy2', 'hysteria2'].contains(Uri.parse(uri).scheme);
  String get protocol {
    final scheme = Uri.parse(uri).scheme;
    return (scheme == 'hy2' ? 'hysteria2' : scheme).toUpperCase();
  }

  // Show only an explicit TLS name. The endpoint and HTTP Host need not
  // match it. Preserve the original URI for the core's protocol checks.
  String get sni {
    try {
      final parsed = Uri.parse(uri);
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
          ? decodeVmessJson(uri)
          : parsed.queryParametersAll;
      final explicit = <String, String>{};
      final peers = <String, String>{};
      for (final entry in fields.entries) {
        final key = entry.key.toLowerCase();
        if (!const {'sni', 'servername', 'server_name', 'peer'}.contains(key)) {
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

  String get server {
    final parsed = Uri.parse(uri);
    if (isVmessJson(parsed)) {
      try {
        final value = decodeVmessJson(uri);
        return value['add'] as String? ?? '';
      } catch (_) {
        return '';
      }
    }
    return parsed.host;
  }

  int get port {
    final parsed = Uri.parse(uri);
    if (isVmessJson(parsed)) {
      try {
        final value = decodeVmessJson(uri);
        return int.tryParse('${value['port']}') ?? 0;
      } catch (_) {
        return 0;
      }
    }
    return hasProfilePort(uri, parsed) ? parsed.port : 0;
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
}

class Subscription {
  const Subscription({
    required this.id,
    required this.url,
    required this.title,
    this.userAgent = 'Velum/0.2',
    this.autoUpdate = false,
    this.intervalMinutes = 360,
    this.lastUpdated,
    this.upload,
    this.download,
    this.total,
    this.expires,
    this.error = '',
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
  final bool autoUpdate;
  final int intervalMinutes;
  final DateTime? lastUpdated;
  final int? upload;
  final int? download;
  final int? total;
  final DateTime? expires;
  final String error;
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
    bool? autoUpdate,
    int? intervalMinutes,
    DateTime? lastUpdated,
    bool replaceUserInfo = false,
    int? upload,
    int? download,
    int? total,
    DateTime? expires,
    String? error,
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
    autoUpdate: autoUpdate ?? this.autoUpdate,
    intervalMinutes: intervalMinutes ?? this.intervalMinutes,
    lastUpdated: lastUpdated ?? this.lastUpdated,
    upload: replaceUserInfo ? upload : upload ?? this.upload,
    download: replaceUserInfo ? download : download ?? this.download,
    total: replaceUserInfo ? total : total ?? this.total,
    expires: replaceUserInfo ? expires : expires ?? this.expires,
    error: error ?? this.error,
    importSummary: importSummary ?? this.importSummary,
    importFormat: importFormat ?? this.importFormat,
    supportUrl: supportUrl ?? this.supportUrl,
    webpageUrl: webpageUrl ?? this.webpageUrl,
    announceText: announceText ?? this.announceText,
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'url': url,
    'title': title,
    'userAgent': userAgent,
    'autoUpdate': autoUpdate,
    'intervalMinutes': intervalMinutes,
    'lastUpdated': lastUpdated?.toIso8601String(),
    'upload': upload,
    'download': download,
    'total': total,
    'expires': expires?.toIso8601String(),
    'error': error,
    if (importFormat != null) 'importFormat': importFormat!.name,
    if (importSummary.isNotEmpty) 'importSummary': importSummary,
    'supportUrl': supportUrl,
    'webpageUrl': webpageUrl,
    'announceText': announceText,
  };
}
