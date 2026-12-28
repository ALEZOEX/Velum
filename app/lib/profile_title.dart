import 'dart:convert';

import 'models.dart';
import 'subscription_agent.dart';

final _privateKey = RegExp(
  r'(?:private[ _-]?key|presharedkey)\s*[:=]|BEGIN .*PRIVATE KEY',
  caseSensitive: false,
);

final _uuid = RegExp(
  r'[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}',
  caseSensitive: false,
);

bool containsProfileCredential(Uri uri, String value) {
  if (_uuid.hasMatch(value)) return true;
  if (uri.scheme != 'vless') return false;
  return (uri.queryParametersAll['pbk'] ?? const <String>[]).any(
    (key) => key.isNotEmpty && value.contains(key),
  );
}

// Cache only the display text. A rename or refresh replaces the immutable row.
final _displayTitles = Expando<String>();

String safeProfileTitle(
  Profile profile, {
  Uri? parsed,
  Map<String, dynamic>? vmess,
}) => _displayTitles[profile] ??= _title(profile, parsed, vmess);

String _title(Profile profile, Uri? parsed, Map<String, dynamic>? vmess) {
  if (parsed == null) {
    final raw = profile.uri;
    parsed = Uri.tryParse(raw);
    if (parsed == null) return 'Сервер';
    vmess = displayVmessFields(raw, parsed);
  }
  final title = profile.name;
  final fallback = Profile.protocolLabel(parsed.scheme);
  try {
    if (sensitiveSubscriptionText(title) ||
        _privateKey.hasMatch(title) ||
        containsProfileCredential(parsed, title) ||
        _repeatsLogin(parsed, title)) {
      return fallback;
    }
    final id = vmess?['id'];
    if (id is String && id.isNotEmpty && title.contains(id)) return fallback;
    if (parsed.scheme == 'vless') {
      for (final entry in parsed.queryParametersAll.entries) {
        if (const {
          'path',
          'privatekey',
          'private_key',
          'private-key',
        }.contains(entry.key.toLowerCase())) {
          for (final value in entry.value) {
            if (value.isNotEmpty && value != '/' && title.contains(value)) {
              return fallback;
            }
          }
        }
      }
    }
  } on FormatException {
    return fallback;
  } on ArgumentError {
    return fallback;
  }
  return title;
}

bool _repeatsLogin(Uri uri, String title) {
  final raw = uri.userInfo;
  if (raw.isEmpty) return false;
  bool repeats(String value) {
    if (value.isEmpty || !title.contains(value)) return false;
    // A one-letter proxy login can occur inside an unrelated place name.
    if (uri.scheme == 'vless' || value.length >= 4) return true;
    return RegExp(
      '(?:^|[^a-zA-Z0-9])${RegExp.escape(value)}(?:[^a-zA-Z0-9]|\$)',
    ).hasMatch(title);
  }

  if (repeats(raw)) return true;
  var login = Uri.decodeComponent(raw);
  if (repeats(login)) return true;
  if (uri.scheme == 'ss' && !login.contains(':')) {
    login = utf8.decode(base64.decode(base64.normalize(login)));
    if (repeats(login)) return true;
  }
  final separator = login.indexOf(':');
  return separator >= 0 && repeats(login.substring(separator + 1));
}
