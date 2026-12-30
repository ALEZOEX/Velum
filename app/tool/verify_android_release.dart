// Explicit post-publication check. No APK is installed or executed.
// Run against the two trusted, signed files retained by the maintainer.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:velum/android_release.dart';
import 'package:velum/android_update_http.dart';

// A newer preview client can see a much larger window than the installed
// preview.11 and .12 releases. Check both channels before downloading APKs.
void verifyCatalogVisibility(String body, String from, String expected) {
  final rows = jsonDecode(body);
  if (rows is! List) throw const FormatException();
  for (final page in [
    if (rows.length > 20) jsonEncode(rows.take(20).toList()),
    body,
  ]) {
    for (final abi in ['arm64-v8a', 'x86_64']) {
      final asset = newestAndroidRelease(
        page,
        installedVersion: from,
        abi: abi,
        strict: true,
      );
      if (asset?.version != expected) throw const FormatException();
    }
  }
}

Future<void> main(List<String> args) async {
  final checkChannels = args.length == 6 && args[3] == '--keep-visible';
  if ((!checkChannels && args.length != 3) ||
      !Directory(args[2]).existsSync()) {
    stderr.writeln(
      'Usage: verify_android_release.dart FROM_VERSION EXPECTED_VERSION SIGNED_DIR'
      ' [--keep-visible OTHER_FROM OTHER_EXPECTED]',
    );
    exitCode = 64;
    return;
  }
  final from = args[0];
  final expected = args[1];
  final signed = Directory(args[2]).absolute;
  final http = AndroidUpdateHttp();
  var step = 'read the release catalog';
  try {
    final catalog = await http.releases();
    if (checkChannels) {
      step = 'verify both splits of the primary update in the first 20 and full catalog';
      verifyCatalogVisibility(catalog, from, expected);
      step = 'verify both splits of the other update in the first 20 and full catalog';
      verifyCatalogVisibility(catalog, args[4], args[5]);
      stdout.writeln(
        'PASS both update channels in the first 20 and full catalog page',
      );
    }
    for (final abi in ['arm64-v8a', 'x86_64']) {
      step = 'find the expected upgrade for $abi';
      final asset = newestAndroidRelease(
        catalog,
        installedVersion: from,
        abi: abi,
        strict: true,
      );
      if (asset == null || asset.version != expected) {
        throw const FormatException();
      }
      step = 'match the local signed $abi APK to the published digest';
      final name = asset.url.pathSegments.last;
      final original = File.fromUri(signed.uri.resolve(name));
      if (await original.length() != asset.size ||
          (await sha256.bind(original.openRead()).first).toString() !=
              asset.sha256) {
        throw const FormatException();
      }
      step = 'download and verify the $abi APK';
      final tmp = await Directory.systemTemp.createTemp('velum-release-check-');
      try {
        await http.download(
          url: asset.url,
          size: asset.size,
          sha256: asset.sha256,
          directory: tmp,
          canContinue: () async => true,
          onProgress: (_) {},
        );
        final apk = File.fromUri(tmp.uri.resolve('candidate.apk'));
        if ((await sha256.bind(apk.openRead()).first).toString() !=
            asset.sha256) {
          throw const FormatException();
        }
        stdout.writeln('PASS $name · ${asset.size} bytes · ${asset.sha256}');
      } finally {
        await tmp.delete(recursive: true);
      }
    }
  } catch (_) {
    // Keep local paths and short-lived redirect credentials out of CI logs.
    stderr.writeln('Failed to $step.');
    exitCode = 1;
  }
}
