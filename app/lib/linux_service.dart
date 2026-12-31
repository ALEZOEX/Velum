import 'dart:convert';
import 'dart:io';

typedef LinuxCommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

enum LinuxInstallMode { polkit, terminal, unsafe }

enum GuardAction { enable, disable, recover }

// pkexec can also return the helper's exit status. These codes are hints
// for the UI, never evidence that a firewall change was or wasn't applied.
enum GuardAuthorizationFailure implements Exception { dismissed, unavailable }

bool validGuardGeneration(Object? value) =>
    value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value);

typedef GuardReceipt = ({String? generation});

/// Only checked, non-secret fields may cross the Polkit boundary.
final class LinuxGuardPlan {
  const LinuxGuardPlan._(
    this.profile,
    this.interface,
    this.endpoint,
    this.protocol,
    this.port,
  );

  final String profile, interface, endpoint, protocol;
  final int port;

  factory LinuxGuardPlan.parse(
    Map<String, dynamic> reply, {
    required String profile,
    required String requestedInterface,
  }) {
    final name = reply['interface'];
    final endpoint = reply['endpoint'];
    final protocol = reply['protocol'];
    final port = reply['port'];
    if (reply.length != 5 ||
        reply['profile'] != profile ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(profile) ||
        name is! String ||
        !RegExp(r'^[a-zA-Z][a-zA-Z0-9_.-]{0,14}$').hasMatch(name) ||
        name == 'lo' ||
        name == 'velum0' ||
        (requestedInterface.isNotEmpty && requestedInterface != name) ||
        endpoint is! String ||
        !RegExp(r'^[0-9a-f:.]{2,45}$').hasMatch(endpoint) ||
        protocol is! String ||
        (protocol != 'tcp' && protocol != 'udp') ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        const {53, 67, 68, 853, 5353, 5355}.contains(port)) {
      throw const FormatException('Некорректные параметры Kill Switch.');
    }
    final address = InternetAddress.tryParse(endpoint);
    if (address == null ||
        address.isLoopback ||
        address.isLinkLocal ||
        address.isMulticast ||
        address.rawAddress.first == 0 ||
        (address.type == InternetAddressType.IPv4 &&
            address.rawAddress.first >= 224) ||
        (address.type == InternetAddressType.IPv6 &&
            (port == 546 || port == 547))) {
      throw const FormatException('Некорректный адрес Kill Switch.');
    }
    return LinuxGuardPlan._(profile, name, endpoint, protocol, port);
  }
}

/// Resolves only explicit, trusted service entry points before Polkit executes
/// them. The privileged installer independently validates files and their data.
class LinuxServiceController {
  LinuxServiceController({
    LinuxCommandRunner? runner,
    Future<bool> Function(String)? exists,
    String? executable,
  }) : _runner = runner ?? _run,
       _exists = exists ?? ((name) => File(name).exists()),
       _executable = executable ?? Platform.resolvedExecutable;

  static const installedDirectory = '/usr/local/lib/velum';
  final LinuxCommandRunner _runner;
  final Future<bool> Function(String) _exists;
  final String _executable;

  static Future<ProcessResult> _run(
    String executable,
    List<String> arguments,
  ) => Process.run(
    executable,
    arguments,
    environment: {'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LC_ALL': 'C'},
  );

  static String _parent(String name) {
    final separator = name.lastIndexOf('/');
    return separator <= 0 ? '/' : name.substring(0, separator);
  }

  static String _join(String folder, String name) =>
      folder == '/' ? '/$name' : '$folder/$name';

  Future<void> _checkTrustedFile(
    String name, {
    bool executable = true,
    int? user,
  }) async {
    if (!name.startsWith('/') ||
        name
            .split('/')
            .skip(1)
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      throw const FormatException('Путь службы должен быть абсолютным.');
    }
    final components = name.split('/');
    var current = '/';
    for (final component in components.skip(1)) {
      current = _join(current, component);
      // stat without -L reports symlinks rather than following the final entry.
      // Each parent is checked separately before the next component is read.
      final result = await _runner('/usr/bin/stat', [
        '--format=%u %f %h',
        '--',
        current,
      ]);
      final fields = result.stdout.toString().trim().split(RegExp(r'\s+'));
      final owner = fields.isNotEmpty ? int.tryParse(fields[0]) : null;
      final mode = fields.length > 1
          ? int.tryParse(fields[1], radix: 16)
          : null;
      final links = fields.length > 2 ? int.tryParse(fields[2]) : null;
      final last = current == name;
      if (result.exitCode != 0 ||
          owner == null ||
          (owner != 0 && owner != user) ||
          mode == null ||
          (mode & 0x12) != 0 ||
          (last && name == guardScript && (mode & 0xe40) != 0x40) ||
          (mode & 0xf000) != (last ? 0x8000 : 0x4000) ||
          (last && ((executable && (mode & 0x49) == 0) || links != 1))) {
        throw FormatException(
          'Небезопасный путь службы: $current. Требуются обычные файлы root '
          'и каталоги без записи для других пользователей; ссылки запрещены.',
        );
      }
    }
  }

  Future<void> _checkEntry(String entry) async {
    await _checkTrustedFile(entry);
    await _checkTrustedFile(
      _join(_parent(entry), 'linux_service_installer.py'),
    );
  }

  Future<ProcessResult> _privileged(List<String> command) async {
    await _checkEntry(command.first);
    try {
      return await _runner('/usr/bin/pkexec', command);
    } on ProcessException catch (error) {
      throw FormatException('Ошибка запуска Polkit: ${error.message}');
    }
  }

  static const guardScript = '$installedDirectory/velum_guard.py';

  Future<GuardReceipt?> changeGuard(
    GuardAction action, {
    required LinuxGuardPlan? plan,
    required String? generation,
    required bool Function() current,
  }) async {
    if ((action == GuardAction.enable) != (plan != null)) return null;
    if (action == GuardAction.disable && !validGuardGeneration(generation)) {
      return null;
    }
    await _checkTrustedFile(guardScript);
    await _checkTrustedFile('/usr/bin/pkexec');
    if (!current()) return null;
    final result = await _runner('/usr/bin/pkexec', [
      guardScript,
      action.name,
      if (plan != null) ...[
        '--confirm-network-lock',
        '--profile',
        plan.profile,
        '--interface',
        plan.interface,
        '--endpoint',
        plan.endpoint,
        '--protocol',
        plan.protocol,
        '--port',
        '${plan.port}',
      ],
      if (action == GuardAction.disable) ...[
        '--confirm-unlock',
        '--generation',
        generation!,
      ],
    ]);
    if (result.exitCode == 126) throw GuardAuthorizationFailure.dismissed;
    if (result.exitCode == 127) throw GuardAuthorizationFailure.unavailable;
    if (result.exitCode != 0) return null;
    final data = jsonDecode(result.stdout as String);
    if (data is! Map<String, dynamic>) return null;
    final accepted = switch (action) {
      GuardAction.enable =>
        data['state'] == 'locked' &&
            data['managed'] == true &&
            validGuardGeneration(data['generation']) &&
            data['interface'] == plan!.interface &&
            data['endpoint'] == plan.endpoint &&
            data['protocol'] == plan.protocol &&
            data['port'] == plan.port,
      GuardAction.disable => data['state'] == 'disabled',
      GuardAction.recover =>
        data['state'] == 'locked' || data['state'] == 'disabled',
    };
    if (!accepted) return null;
    return (
      generation: action == GuardAction.enable
          ? data['generation'] as String
          : null,
    );
  }

  Future<ProcessResult> control(String action) async {
    if (!['start', 'stop', 'restart', 'status', 'uninstall'].contains(action)) {
      throw const FormatException('Неизвестное действие службы.');
    }
    return _privileged(['$installedDirectory/velum-service-control', action]);
  }

  Future<ProcessResult> install({required String tokenFile}) async {
    if (!tokenFile.startsWith('/')) {
      throw const FormatException('Путь токена должен быть абсолютным.');
    }
    final command = await _installer();
    return _privileged([...command, '--token-file', tokenFile]);
  }

  // Never reuse a probe result for execution. A bundle can change while the
  // dialog is open. User-owned paths are only eligible for terminal guidance.
  Future<LinuxInstallMode> installationMode() async {
    try {
      final command = await _installer();
      await _checkEntry(command.first);
      return LinuxInstallMode.polkit;
    } on FormatException {
      // Only a complete, user-owned desktop bundle can use the manual path.
    } on ProcessException {
      return LinuxInstallMode.unsafe;
    }

    try {
      final folder = _parent(_executable);
      final candidate = _join(folder, 'scripts/install-linux-service.sh');
      if (await _exists('$installedDirectory/velum-service-control') ||
          !await _exists(candidate)) {
        return LinuxInstallMode.unsafe;
      }
      final identity = await _runner('/usr/bin/id', ['-u']);
      final uid = int.tryParse(identity.stdout.toString().trim());
      if (identity.exitCode != 0 || uid == null || uid <= 0) {
        return LinuxInstallMode.unsafe;
      }
      final bundle = await _runner('/usr/bin/stat', [
        '--format=%u',
        '--',
        folder,
      ]);
      if (bundle.exitCode != 0 || bundle.stdout.toString().trim() != '$uid') {
        return LinuxInstallMode.unsafe;
      }
      await _checkTrustedFile(_executable, user: uid);
      await _checkTrustedFile(
        _join(folder, 'scripts/init-client.py'),
        executable: false,
        user: uid,
      );
      await _checkBundle(folder, user: uid);
      return LinuxInstallMode.terminal;
    } on FormatException {
      return LinuxInstallMode.unsafe;
    } on ProcessException {
      return LinuxInstallMode.unsafe;
    }
  }

  Future<List<String>> _installer() async {
    final installed = '$installedDirectory/velum-service-control';
    if (await _exists(installed) &&
        await _exists('$installedDirectory/linux_service_installer.py')) {
      return [installed, 'install'];
    }
    // A root-owned source checkout may be used by a development GUI. Walk from
    // its executable, never from cwd, HOME or an environment-provided PATH.
    var folder = _parent(_executable);
    while (true) {
      final candidate = _join(folder, 'scripts/install-linux-service.sh');
      if (await _exists(candidate)) {
        await _checkBundle(folder);
        return [candidate];
      }
      final parent = _parent(folder);
      if (parent == folder) break;
      folder = parent;
    }
    throw const FormatException('trusted-installer-required');
  }

  Future<void> _checkBundle(String folder, {int? user}) async {
    Future<void> check(String path, {bool executable = true}) =>
        _checkTrustedFile(path, executable: executable, user: user);

    if (user != null) {
      await check(_join(folder, 'scripts/install-linux-service.sh'));
      await check(_join(folder, 'scripts/linux_service_installer.py'));
    }
    await check(_join(folder, 'bin/velumd'));
    await check(_join(folder, 'bin/sing-box'));
    await check(_join(folder, 'scripts/uninstall-linux-service.sh'));
    await check(_join(folder, 'packaging/linux/velum-service-control'));
    await check(
      _join(folder, 'packaging/linux/app.velum.service.policy'),
      executable: false,
    );
    if (await _exists(_join(folder, 'bin/xray'))) {
      await check(_join(folder, 'bin/xray'));
    }
  }
}
