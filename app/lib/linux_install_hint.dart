import 'dart:io';

const _installer = 'scripts/install-linux-service.sh';
const _prepare = 'scripts/init-client.py';
const _steps = 'python3 ./$_prepare && sudo ./$_installer';

/// Only generate an absolute command for the running desktop bundle.
/// Flutter source builds may have an unrelated installer higher up the tree.
String linuxInstallCommand(String executable) {
  final folder = File(executable).parent.path;
  if (!executable.endsWith('/velum') ||
      !folder.startsWith('/') ||
      folder.contains(
        RegExp(r'[\x00-\x1f\x7f-\x9f\u2028\u2029\u202a-\u202e\u2066-\u2069]'),
      ) ||
      !File('$folder/$_installer').existsSync() ||
      !File('$folder/$_prepare').existsSync()) {
    return _steps;
  }
  final quoted = folder.replaceAll("'", r"'\''");
  return "(cd -P -- '$quoted' && $_steps)";
}
