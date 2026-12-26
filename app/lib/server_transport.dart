import 'models.dart';

// Classify the configured transport only. TCP probe eligibility also includes
// WebSocket and XHTTP, and free text may match a name or SNI instead.
typedef ServerTransport = ({String name, List<String> security});

ServerTransport serverTransport(Profile profile) {
  if (!profile.tcpProbeSupported) return const (name: 'UDP', security: []);
  final uri = Uri.parse(profile.uri);
  if (!const {'vmess', 'vless', 'trojan'}.contains(uri.scheme)) {
    return const (name: 'TCP', security: []);
  }
  try {
    final vmess = isVmessJson(uri);
    final fields = vmess ? decodeVmessJson(profile.uri) : uri.queryParameters;
    final security = fields[vmess ? 'tls' : 'security'];
    return (
      name: switch (fields[vmess ? 'net' : 'type']) {
        null || '' || 'tcp' || 'raw' => 'TCP',
        'xhttp' || 'splithttp' => 'XHTTP',
        'ws' => 'WS',
        'grpc' => 'gRPC',
        'http' || 'h2' => 'HTTP/2',
        'httpupgrade' => 'HTTPUpgrade',
        _ => 'Другой',
      },
      // Never search the full URI or show arbitrary query values in a row.
      security: [
        if (security == 'reality') 'REALITY',
        if (security == 'tls') 'TLS',
        if (fields['flow'] == 'xtls-rprx-vision') 'VISION',
      ],
    );
  } on FormatException {
    return const (name: 'Другой', security: []);
  }
}
