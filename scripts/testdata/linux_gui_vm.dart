import 'dart:convert';
import 'dart:io';

import '../../app/lib/linux_service.dart';

// The guest runs this executable beside bundle/velum as an unprivileged user.
// Only stat runs here. The VM fixture checks the entire pkexec request before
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
  final controller = LinuxServiceController(runner: run);
  try {
    final result = args.first == 'install'
        ? await controller.install(tokenFile: args[1])
        : await controller.control(args.first);
    exitCode = result.exitCode;
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 42;
  }
}
