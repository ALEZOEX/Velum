import 'dart:convert';
import 'dart:io';

import '../../app/lib/linux_service.dart';

// The guest runs this executable beside bundle/velum as an unprivileged user.
// In mocked mode only stat runs here. The VM checks the pkexec request before
// executing its own expected command and returning the process result.
Future<ProcessResult> run(String executable, List<String> arguments) async {
  if (executable == '/usr/bin/stat') {
    return Process.run(executable, arguments, environment: {'LC_ALL': 'C'});
  }
  if (executable != '/usr/bin/pkexec') {
    throw StateError('Unexpected executable');
  }
  stdout.writeln(jsonEncode([executable, ...arguments]));
  await stdout.flush();
  final result = jsonDecode(stdin.readLineSync()!) as Map<String, dynamic>;
  return ProcessResult(
    0,
    result['code'] as int,
    result['stdout'],
    result['stderr'],
  );
}

Future<void> main(List<String> args) async {
  if (!File('/run/velum-f2-disposable').existsSync()) {
    throw StateError('Use the disposable Linux VM wrapper');
  }
  final real = args.first == '--polkit';
  final action = real ? args[1] : args.first;
  final guard = real && action.startsWith('guard-');
  var invoked = false;

  Future<ProcessResult> interactive(
    String executable,
    List<String> arguments,
  ) async {
    if (executable == '/usr/bin/stat') return run(executable, arguments);
    // Compare every argument with the guest harness's independent expectation.
    // Inherit the guest PTY so the internal text agent can authenticate.
    if (invoked || executable != '/usr/bin/pkexec') {
      throw StateError('Unexpected interactive executable');
    }
    if (jsonEncode(arguments) != jsonEncode(args.sublist(2))) {
      throw StateError('Unexpected interactive arguments');
    }
    if (!stdin.hasTerminal || !stdout.hasTerminal) {
      throw StateError('Missing interactive terminal');
    }
    invoked = true;
    if (guard) {
      // The guard controller validates the actual JSON receipt. pkexec's
      // internal agent opens the controlling terminal for its own dialogue.
      return Process.run(executable, arguments);
    }
    final child = await Process.start(
      executable,
      arguments,
      mode: ProcessStartMode.inheritStdio,
    );
    return ProcessResult(child.pid, await child.exitCode, '', '');
  }

  final controller = LinuxServiceController(runner: real ? interactive : run);
  try {
    if (guard) {
      final session = await Process.run('/usr/bin/loginctl', [
        'show-session',
        'self',
        '-p',
        'Active',
        '-p',
        'Seat',
        '-p',
        'Remote',
      ]);
      final fields = LineSplitter.split(session.stdout as String).toSet();
      if (session.exitCode != 0 ||
          !fields.containsAll(['Active=yes', 'Seat=seat0', 'Remote=no'])) {
        throw StateError('Missing active VM session');
      }
      final command = args.sublist(2);
      final enabling = action == 'guard-enable';
      if ((!enabling && action != 'guard-disable') ||
          command.length != (enabling ? 13 : 5)) {
        throw StateError('Unexpected guard command');
      }
      final plan = enabling
          ? LinuxGuardPlan.parse(
              {
                'profile': command[4],
                'interface': command[6],
                'endpoint': command[8],
                'protocol': command[10],
                'port': int.parse(command[12]),
              },
              profile: command[4],
              requestedInterface: command[6],
            )
          : null;
      final receipt = await controller.changeGuard(
        enabling ? GuardAction.enable : GuardAction.disable,
        plan: plan,
        generation: enabling ? null : command[4],
        current: () => true,
      );
      if (!invoked || receipt == null) {
        throw StateError('Missing interactive guard receipt');
      }
      return;
    }
    final result = action == 'install'
        ? await controller.install(tokenFile: args.last)
        : await controller.control(action);
    if (real && !invoked) throw StateError('Missing interactive request');
    exitCode = result.exitCode;
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 42;
  }
}
