/// Selects Xray explicitly while preserving opaque provider query values.
Uri xraySubscriptionSource(Uri source) {
  const invalid = FormatException('Invalid subscription source');
  if (source.scheme != 'https' ||
      source.host.isEmpty ||
      source.userInfo.isNotEmpty ||
      source.authority.contains('@')) {
    throw invalid;
  }

  // Some servers also treat a semicolon as a query separator.
  if (source.query.contains(';')) throw invalid;
  final fields = source.query.isEmpty ? <String>[] : source.query.split('&');
  int? formatIndex;
  for (var i = 0; i < fields.length; i++) {
    final field = fields[i];
    final separator = field.indexOf('=');
    final rawName = separator < 0 ? field : field.substring(0, separator);
    String name;
    try {
      name = Uri.decodeQueryComponent(rawName);
    } on FormatException {
      throw invalid;
    } on ArgumentError {
      throw invalid;
    }
    // Reject double escaping, hidden separators and array-style format keys.
    if (name.contains(RegExp(r'[%&;=\x00-\x1f]')) ||
        name.trim().toLowerCase().startsWith('format[')) {
      throw invalid;
    }
    if (name.trim().toLowerCase() != 'format') continue;
    if (formatIndex != null ||
        (field != 'format=xray' && field != 'format=links')) {
      throw invalid;
    }
    formatIndex = i;
  }

  if (formatIndex == null) {
    fields.add('format=xray');
  } else {
    if (fields[formatIndex] == 'format=xray') return source;
    fields[formatIndex] = 'format=xray';
  }
  return source.replace(query: fields.join('&'));
}
