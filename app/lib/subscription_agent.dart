// A subscription User-Agent is visible to the provider and stored with the
// profile. Keep the same input policy on first import and subsequent edits.
final _credential = RegExp(
  r'://|\b(?:basic|bearer)\s+|(?:token|password|secret|authorization|api[-_]?key)\s*[:=]',
  caseSensitive: false,
);

bool sensitiveSubscriptionText(String value) => _credential.hasMatch(value);

String? validateSubscriptionAgent(String? value) {
  if (value == null) return null;
  if (value.trim().isEmpty ||
      value.length > 256 ||
      RegExp(r'[^\x20-\x7e]').hasMatch(value) ||
      sensitiveSubscriptionText(value)) {
    return 'Введите до 256 печатных символов ASCII без ссылок и ключей.';
  }
  return null;
}
