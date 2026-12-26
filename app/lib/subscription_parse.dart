import 'dart:convert';
import 'dart:isolate';

import 'imports.dart';
import 'server_transport.dart';

typedef SubscriptionCounts = ({int withSni, int tcp, int xhttp});

// Keep the worker's closure independent of the client, its sockets and headers.
Future<({SubscriptionImport parsed, SubscriptionCounts? counts})>
parseFetchedSubscription(String body, String id, {bool preview = false}) async {
  ({SubscriptionImport parsed, SubscriptionCounts? counts}) parse() {
    final parsed = parseSubscription(_joinSections(body), subscriptionId: id);
    if (!preview) return (parsed: parsed, counts: null);
    var tcp = 0;
    var xhttp = 0;
    var withSni = 0;
    for (final profile in parsed.profiles) {
      final transport = serverTransport(profile).name;
      if (transport == 'TCP') tcp++;
      if (transport == 'XHTTP') xhttp++;
      if (profile.sni.isNotEmpty) withSni++;
    }
    return (parsed: parsed, counts: (withSni: withSni, tcp: tcp, xhttp: xhttp));
  }

  // This is a scheduling threshold in code units. The parser enforces bytes.
  if (body.length < 4096) return parse();
  return Isolate.run(parse);
}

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
  // Latin-1 keeps byte offsets even when labels contain UTF-8 characters.
  final raw = latin1.decode(bytes);
  // Match whole schemes first. A normal fold can split 'vle' from 'ss://'.
  final folds = _foldOffsets(section).iterator;
  if (!folds.moveNext()) return text;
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

String _joinSections(String body) {
  final payload = body.trim();
  if (payload.startsWith('[') ||
      payload.startsWith('{') ||
      payload.contains('://') ||
      !payload.contains(RegExp(r'[\r\n]'))) {
    return body;
  }
  if (utf8.encode(body).length > maxImportBytes) {
    throw const FormatException('Подписка больше 1 МБ.');
  }
  final parts = <String>[];
  var start = 0;
  for (final boundary in _sectionBreak.allMatches(payload)) {
    if (parts.length >= maxProfiles - 1) {
      throw const FormatException('Допустимо от 1 до 500 профилей.');
    }
    parts.add(_decodeSection(payload.substring(start, boundary.start)));
    start = boundary.end;
  }
  final last = _decodeSection(payload.substring(start));
  if (parts.isEmpty) return body;
  parts.add(last);
  for (final part in parts) {
    if (!const LineSplitter()
        .convert(part)
        .any((line) => _scheme.matchAsPrefix(line.trimLeft()) != null)) {
      throw _invalid;
    }
  }
  // Validate and deduplicate the whole feed with the existing parser.
  return base64.encode(utf8.encode(parts.join('\n')));
}
