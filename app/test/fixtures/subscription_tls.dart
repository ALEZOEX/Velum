import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_response.dart';

/// An ephemeral loopback HTTPS provider with a client that trusts its own
/// test certificate. Tests control the response and own the server lifetime.
class SubscriptionTls {
  SubscriptionTls._(this.server, this.trustedContext);

  final HttpServer server;
  final SecurityContext trustedContext;

  static Future<SubscriptionTls> bind() async {
    final directory = await Directory.systemTemp.createTemp('velum-tls-');
    try {
      final cert = '${directory.path}/cert.pem';
      final key = '${directory.path}/key.pem';
      final generated = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'ec',
        '-pkeyopt',
        'ec_paramgen_curve:P-256',
        '-nodes',
        '-keyout',
        key,
        '-out',
        cert,
        '-days',
        '1',
        '-subj',
        '/CN=localhost',
        '-addext',
        'subjectAltName=IP:127.0.0.1',
      ]);
      expect(generated.exitCode, 0);
      final serverContext = SecurityContext()
        ..useCertificateChain(cert)
        ..usePrivateKey(key);
      final trustedContext = SecurityContext()..setTrustedCertificates(cert);
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        serverContext,
      );
      return SubscriptionTls._(server, trustedContext);
    } finally {
      await directory.delete(recursive: true);
    }
  }

  Future<String> fetch(String path) async {
    final client = HttpClient(context: trustedContext)
      ..findProxy = (_) => 'DIRECT';
    try {
      final result = await fetchSubscriptionResponse(
        client,
        Uri.parse('https://127.0.0.1:${server.port}/$path'),
        'test',
      );
      return result.body;
    } finally {
      client.close(force: true);
    }
  }
}
