import 'dart:convert';

// An '=' followed by a line break and new data terminates a Base64
// document. Whitespace alone can be a fold inside a single document.
final _sectionBreak = RegExp(r'(?<==)[ \t]*[\r\n]\s*(?=[a-zA-Z0-9+/_-])');
final _scheme = RegExp(
  r'(?:vless|vmess|trojan|ss|hy2|hysteria2|socks5?|https?)://',
  caseSensitive: false,
);
const _invalid = FormatException(
  'Ожидается список ссылок или Base64-подписка.',
);

String _decodeSection(String section) {
  final compact = section.replaceAll(RegExp(r'\s+'), '');
  final List<int> bytes;
  final String text;
  try {
    bytes = base64.decode(base64.normalize(compact));
    text = utf8.decode(bytes).trim();
  } on FormatException {
    throw _invalid;
  }
  if (text.startsWith('[') || text.startsWith('{')) return text;

  // If two unpadded lists meet on a quartet boundary, decoding as one
  // can silently append the next URI to a label. Reject ambiguous folds.
  // Match whole schemes first. A normal fold can split 'vle' from 'ss://'.
  final folds = _foldOffsets(section).iterator;
  if (!folds.moveNext()) return text;
  // Latin-1 keeps byte offsets even when labels contain UTF-8 characters.
  final raw = latin1.decode(bytes);
  for (final scheme in _scheme.allMatches(raw)) {
    var start = scheme.start;
    while (start > 0) {
      if (raw[start - 1] == ' ' || raw[start - 1] == '\t') {
        start--;
      } else if (start >= 3 && raw.startsWith('\xef\xbb\xbf', start - 3)) {
        start -= 3;
      } else {
        break;
      }
    }
    if (start == 0 || raw[start - 1] == '\n' || raw[start - 1] == '\r') {
      continue;
    }
    while (folds.current < start) {
      if (!folds.moveNext()) return text;
      // Latin-1 keeps byte offsets even when labels contain UTF-8 characters.
      final raw = latin1.decode(bytes);
    }
    if (folds.current <= scheme.start) throw _invalid;
  }
  return text;
}

Iterable<int> _foldOffsets(String section) sync* {
  var removed = 0;
  for (final gap in RegExp(r'\s+').allMatches(section)) {
    final offset = gap.start - removed;
    removed += gap.end - gap.start;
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
