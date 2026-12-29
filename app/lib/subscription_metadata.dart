import 'dart:convert';

import 'package:characters/characters.dart' show StringCharacters;

import 'subscription_base64.dart';

/// Only passive account fields are allowed in a link-list preamble.
/// Routing, request options and links to other feeds are never instructions.
const subscriptionAccountFields = {
  'profile-title',
  'profile-update-interval',
  'subscription-userinfo',
  'support-url',
  'profile-web-page-url',
  'announce',
};

final _controls = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u2028\u2029\u202a-\u202e\u2066-\u2069]',
);

/// Read the initial comment block in the first decoded document only.
/// A later comment can belong to a nested provider or a single server.
Map<String, String> subscriptionPreamble(String document) {
  final values = <String, String>{};
  final ambiguous = <String>{};
  var start = 0;
  // A metadata line has to precede a server, hence always has a line break.
  for (final separator in subscriptionLineBreaks.allMatches(document)) {
    final line = document.substring(start, separator.start).trim();
    start = separator.end;
    if (line.isEmpty) continue;
    if (!line.startsWith('#')) break;
    final colon = line.indexOf(':');
    if (colon < 2 || colon > 32) continue;
    final name = line.substring(1, colon).trim().toLowerCase();
    if (!subscriptionAccountFields.contains(name)) continue;
    final value = line.substring(colon + 1).trim();
    if (value.isEmpty ||
        value.length > 4096 ||
        _controls.hasMatch(value) ||
        (values.containsKey(name) && values[name] != value)) {
      ambiguous.add(name);
      continue;
    }
    values[name] = value;
  }
  values.removeWhere((key, _) => ambiguous.contains(key));
  return values;
}

String? _text(String? raw) {
  if (raw == null || raw.length > 4096) return null;
  if (!raw.startsWith('base64:')) return raw.trim();
  try {
    return utf8
        .decode(base64.decode(base64.normalize(raw.substring(7))))
        .trim();
  } on FormatException {
    return null;
  }
}

/// Discovery and the saved name must agree about the same provider title.
String? providerTitle(String? raw) {
  var title = _text(raw);
  if (title == null) return null;
  if (title.contains('%')) {
    try {
      title = Uri.decodeComponent(title).trim();
    } on FormatException {
      // A literal percent sign is valid in a name.
    } on ArgumentError {
      // Keep the literal title, as for malformed percent escapes.
    }
  }
  if (title.isEmpty || title.length > 200 || _controls.hasMatch(title)) {
    return null;
  }
  return title;
}

/// Plain text only. Old backups store the original encoded field as well.
String providerAnnouncement(String? raw) {
  final value = _text(raw)?.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
  if (value == null || _controls.hasMatch(value)) return '';
  final chars = value.characters;
  if (chars.length <= 200) return value;
  return chars.take(199).toString().trimRight() + '…';
}
