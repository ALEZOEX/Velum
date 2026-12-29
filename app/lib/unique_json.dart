import 'dart:convert';

/// Never let a later JSON field silently replace a routing decision or a
/// credential. On the Dart VM the reviver sees each field before duplicate
/// names (including escaped spellings) are folded into the same map key.
Object? decodeUniqueJson(
  String input, {
  required String invalidMessage,
  String duplicateMessage = 'Импорт отменён. В JSON есть повторяющиеся поля.',
  bool rejectUnpairedSurrogates = false,
}) {
  var duplicates = 0;
  final Object? decoded;
  try {
    decoded = jsonDecode(
      input,
      reviver: (key, value) {
        // A lone surrogate in a route would change a process name on UTF-8
        // encoding. Valid pairs form a single rune.
        if (rejectUnpairedSurrogates &&
            value is String &&
            value.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
          throw const FormatException();
        }
        if (key is String) duplicates++;
        if (value is Map) duplicates -= value.length;
        return value;
      },
    );
  } catch (_) {
    // Parser failures may include an excerpt of a private document.
    throw FormatException(invalidMessage);
  }
  if (duplicates != 0) throw FormatException(duplicateMessage);
  return decoded;
}
