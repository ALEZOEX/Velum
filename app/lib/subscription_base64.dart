import 'dart:convert';

// Plain and encoded lists must agree on what starts a new profile.
final subscriptionLineBreaks = RegExp(r'[\r\n\u0085\u2028\u2029]+');
final _gap = RegExp(r'[\s\u0085]+');

// An '=' followed by a line break and new data terminates a Base64
// document. Whitespace alone can be a fold inside a single document.
final _sectionBreak = RegExp(
  r'(?<==)[ \t]*[\r\n\u0085\u2028\u2029][\s\u0085]*(?=[a-zA-Z0-9+/_-])',
);
final _scheme = RegExp(
  r'(?:vless|vmess|trojan|ss|hy2|hysteria2|socks5?|https?)://',
  caseSensitive: false,
);
const _invalid = FormatException(
  'Ожидается список ссылок или Base64-подписка.',
);

String _decodeSection(String section) {
  final compact = section.replaceAll(_gap, '');
  final List<int> bytes;
  final String raw;
  try {
    bytes = base64.decode(base64.normalize(compact));
    raw = utf8.decode(bytes);
  } on FormatException {
    throw _invalid;
  }
  final text = raw.trim();
  if (text.startsWith('[') || text.startsWith('{')) return text;

  // If two unpadded lists meet on a quartet boundary, decoding as one
  // can silently append the next URI to a label. Reject ambiguous folds.
  // Match whole schemes first. A normal fold can split 'vle' from 'ss://'.
  final folds = _foldOffsets(section).iterator;
  if (!folds.moveNext()) return text;
  // URI offsets use UTF-16, folds use UTF-8 bytes. Only convert spans up
  // to ambiguous matches, once each. The decoder strips one leading BOM.
  var cursor = 0;
  var offset =
      bytes.length >= 3 &&
          bytes[0] == 0xef &&
          bytes[1] == 0xbb &&
          bytes[2] == 0xbf
      ? 3
      : 0;
  for (final scheme in _scheme.allMatches(raw)) {
    var start = scheme.start;
    while (start > 0 &&
        raw[start - 1].trim().isEmpty &&
        !subscriptionLineBreaks.hasMatch(raw[start - 1])) {
      start--;
    }
    if (start == 0 || subscriptionLineBreaks.hasMatch(raw[start - 1])) {
      continue;
    }
    offset += utf8.encode(raw.substring(cursor, start)).length;
    cursor = start;
    while (folds.current < offset) {
      if (!folds.moveNext()) return text;
    }
    final indent = utf8.encode(raw.substring(start, scheme.start)).length;
    if (folds.current <= offset + indent) throw _invalid;
  }
  return text;
}

// base64.normalize treats each %XX escape as one symbol, even when
// whitespace was removed inside it before decoding.
final _foldTokens = RegExp(
  r'%[\s\u0085]*[\da-fA-F][\s\u0085]*[\da-fA-F]|[\s\u0085]+',
);

Iterable<int> _foldOffsets(String section) sync* {
  var removed = 0;
  for (final token in _foldTokens.allMatches(section)) {
    if (section[token.start] == '%') {
      removed += token.end - token.start - 1;
      continue;
    }
    final offset = token.start - removed;
    removed += token.end - token.start;
    if (offset % 4 == 0) yield offset ~/ 4 * 3;
  }
}

/// Preserve explicit document boundaries until each section has been checked.
/// A single document may itself be wrapped across many lines.
List<String> decodeSubscriptionSections(String payload, int maxSections) {
  final parts = <String>[];
  var start = 0;
  for (final boundary in _sectionBreak.allMatches(payload)) {
    if (parts.length >= maxSections - 1) {
      throw FormatException('Допустимо от 1 до $maxSections профилей.');
    }
    parts.add(_decodeSection(payload.substring(start, boundary.start)));
    start = boundary.end;
  }
  parts.add(_decodeSection(payload.substring(start)));
  return parts;
}
