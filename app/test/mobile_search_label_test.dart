import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/mobile_profile_info.dart';
import 'package:velum/models.dart';

class _CountedProfile extends Profile {
  _CountedProfile(String raw) : super(raw, 'Node');

  int reads = 0;

  @override
  String get uri {
    reads++;
    return super.uri;
  }
}

String _legacyLabel(Profile profile) {
  final server = profile.server;
  final host = server.contains(':') ? '[$server]' : server;
  final sni = profile.sni;
  return [
    profile.name,
    '$host:${profile.port}',
    if (sni.isNotEmpty) 'SNI $sni',
    mobileTransport(profile),
  ].join(' ').toLowerCase();
}

String _vmess(String json) => 'vmess://${base64Encode(utf8.encode(json))}';

void main() {
  test('large mixed sources touch each link once during initial indexing', () {
    for (final size in [193, 500]) {
      final rows = [
        for (var i = 0; i < size; i++)
          _CountedProfile(
            i.isEven
                ? 'vless://hidden@host.invalid:443?type=xhttp&sni=front$i.invalid'
                : _vmess(
                    '{"add":"host.invalid","port":443,"sni":"front$i.invalid","id":"hidden"}',
                  ),
          ),
      ];
      final labels = rows.map(mobileSearchLabel).toList();
      expect(rows.fold<int>(0, (n, row) => n + row.reads), size);
      expect(labels.toSet(), hasLength(size));
      expect(labels.where((s) => s.contains('hidden')), isEmpty);
      expect(labels.last, contains('sni front${size - 1}.invalid'));
      for (var i = 0; i < size; i++) {
        expect(labels[i], _legacyLabel(rows[i]));
      }
    }
  });

  test('search reads the link once and indexes only visible fields', () {
    final cases = {
      'vless://hidden@[2001:db8::1]:443?type=xhttp&security=reality'
              '&flow=xtls-rprx-vision&sni=Front.Invalid&pbk=hidden&path=hidden'
              '&host=hidden.invalid#hidden':
          'node [2001:db8::1]:443 sni front.invalid vless · xhttp · reality · vision',
      'vless://hidden@edge.invalid:80?sni=hidden.invalid&sni=hidden.invalid':
          'node edge.invalid:80 vless · tcp',
      'trojan://hidden@edge.invalid:443?type=ws&sni=a.invalid&serverName=b.invalid':
          'node edge.invalid:443 trojan',
      'hy2://hidden@edge.invalid:444?peer=front.invalid':
          'node edge.invalid:444 sni front.invalid hysteria2',
      'wireguard://edge.invalid:51820?privateKey=hidden':
          'node edge.invalid:51820 wireguard · udp',
      'https://edge.invalid:443': 'node edge.invalid:443 https',
      'https://edge.invalid': 'node edge.invalid:0 https',
      'vmess://hidden@[2001:db8::2]:443?type=ws&security=tls':
          'node [2001:db8::2]:443 vmess · ws · tls',
      _vmess(
        '{"add":"Edge.Invalid","port":"8443","net":"grpc","tls":"tls",'
        '"id":"hidden","ps":"hidden","host":"hidden.invalid","sni":"front.invalid"}',
      ): 'node edge.invalid:8443 sni front.invalid vmess · grpc · tls',
      _vmess('{"add":"2001:db8::3","port":443,"peer":"front.invalid"}'):
          'node [2001:db8::3]:443 sni front.invalid vmess · tcp',
      _vmess('{"add":"hidden.invalid","sni":"a.invalid","sni":"b.invalid"}'):
          'node :0 vmess',
      _vmess('{"add":"hidden.invalid","allowInsecure":true}'): 'node :0 vmess',
    };
    for (final entry in cases.entries) {
      final profile = _CountedProfile(entry.key);
      final label = mobileSearchLabel(profile);
      expect(profile.reads, 1);
      expect(label, entry.value);
      expect(label, _legacyLabel(profile));
      expect(label, isNot(contains('hidden')));
    }
  });
}
