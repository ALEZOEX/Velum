import 'dart:convert';

// Structure of the Linux Happ 4.3.0 (318) clipboard export in the isolated
// lab. All endpoints are synthetic. No external files or clients are needed.
const happClipboardFixture = <String, Object>{
  'BlockIp': [],
  'BlockSites': ['domain:block.example.org'],
  'DirectIp': ['198.51.100.10'],
  'DirectSites': [],
  'DnsHosts': {'remote.invalid': '192.0.2.1', 'domestic.invalid': '192.0.2.2'},
  'DomainStrategy': 'AsIs',
  'DomesticDNSDomain': 'https://domestic.invalid/dns-query',
  'DomesticDNSIP': '192.0.2.2',
  'DomesticDNSType': 'DoH',
  'FakeDNS': 'false',
  'Geoipurl': 'https://assets.invalid/geoip.dat',
  'Geositeurl': 'https://assets.invalid/geosite.dat',
  'GlobalProxy': 'true',
  'LastUpdated': 1700000000,
  'Name': 'VelumLab',
  'ProxyIp': [],
  'ProxySites': ['domain:proxy.example.org'],
  'RemoteDNSDomain': 'https://remote.invalid/dns-query',
  'RemoteDNSIP': '192.0.2.1',
  'RemoteDNSType': 'DoH',
  'RouteOrder': 'block-proxy-direct',
};

String happClipboardLink([Map<String, Object?> changes = const {}]) {
  final json = const JsonEncoder.withIndent('    ')
      .convert({...happClipboardFixture, ...changes});
  return 'happ://routing/add/${base64.encode(utf8.encode('$json\n'))}';
}
