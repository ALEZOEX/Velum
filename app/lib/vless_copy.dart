import 'imports.dart';
import 'models.dart';

const _tlsNames = {'sni', 'servername', 'server_name', 'peer'};

/// An editor for a subscription snapshot. Only the endpoint and TLS identity
/// are editable. Never derive the TLS identity from XHTTP's HTTP Host.
class VlessCopy {
  VlessCopy._(this._uri, this._query, this._withoutSni, this._name);

  final Uri _uri;
  final String _query;
  final String _withoutSni;
  final String _name;
  String get sni => _name.isEmpty ? address : _name;
  String get address => _uri.host;
  int get port => _uri.port;

  static VlessCopy? fromSubscription(Profile source) {
    if (source.subscriptionId == null) return null;
    final raw = source.uri.split('#').first;
    final uri = singleImportUri(raw);
    if (uri == null ||
        uri.scheme != 'vless' ||
        uri.userInfo.isEmpty ||
        !Profile.validServerName(uri.host) ||
        uri.port < 1 ||
        uri.port > 65535) {
      return null;
    }
    try {
      final fields = uri.queryParametersAll;
      if (fields.values.any((values) => values.length != 1)) return null;
      final security = fields['security']?.single;
      final transport = fields['type']?.single;
      if (!const {'tls', 'reality'}.contains(security) ||
          !const {null, '', 'tcp', 'xhttp', 'splithttp'}.contains(transport)) {
        return null;
      }
      final name = source.sni;
      for (final entry in fields.entries) {
        final key = entry.key.toLowerCase();
        if (const {
          'allowinsecure',
          'insecure',
          'skip-cert-verify',
        }.contains(key)) {
          return null;
        }
        if (_tlsNames.contains(key) &&
            entry.value.single.isNotEmpty &&
            (name.isEmpty || !Profile.validServerName(entry.value.single))) {
          return null;
        }
      }
      if (security == 'reality' && name.isEmpty) return null;
      final initial = name.isEmpty ? uri.host : name;
      if (initial.toLowerCase() == 'frommitm') return null;
      // Keep every unedited query component byte-for-byte, including
      // provider-specific escaping in XHTTP's path and Host.
      final query = raw.substring(raw.indexOf('?') + 1);
      final filtered = query.split('&').where((field) {
        final key = Uri.decodeQueryComponent(field.split('=').first);
        return !_tlsNames.contains(key.toLowerCase());
      });
      return VlessCopy._(uri, query, filtered.join('&'), name);
    } on FormatException {
      return null;
    } on ArgumentError {
      // Decoding an invalid percent escape in a raw key can throw this.
      return null;
    }
  }

  Profile build({
    required String address,
    required String port,
    required String sni,
  }) {
    var host = address.trim();
    if (host.startsWith('[') && host.endsWith(']') && host.contains(':')) {
      host = host.substring(1, host.length - 1);
    }
    if (!Profile.validServerName(host)) {
      throw const FormatException('Введите домен или IP без порта.');
    }
    final digits = port.trim();
    final number = RegExp(r'^\d{1,5}$').hasMatch(digits)
        ? int.tryParse(digits)
        : null;
    if (number == null || number < 1 || number > 65535) {
      throw const FormatException('Укажите порт от 1 до 65535.');
    }
    final name = sni.trim();
    if (!Profile.validServerName(name) || name.toLowerCase() == 'frommitm') {
      throw const FormatException('Укажите корректное имя сервера для SNI.');
    }
    final endpoint = Uri(
      scheme: 'vless',
      userInfo: _uri.userInfo,
      host: host,
      port: number,
    );
    // Pin an implicit TLS name when moving the endpoint. Replace all
    // aliases together so a stale peer cannot become the TLS name.
    final query = name == _name || _name.isEmpty && name == endpoint.host
        ? _query
        : '$_withoutSni&sni=${Uri.encodeQueryComponent(name)}';
    final server = host.contains(':') ? '[$host]' : host;
    final title = 'Личная копия · $server:$number';
    final label = Uri.encodeComponent(
      title.length <= 200 ? title : 'Личная копия',
    );
    return parseProfile('$endpoint${_uri.path}?$query#$label');
  }
}
