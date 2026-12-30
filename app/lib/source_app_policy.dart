import 'dart:io';

import 'process_picker.dart';
import 'route_profiles.dart';
import 'route_rules.dart';

enum SourceAppMode { provider, direct, only }

const _invalid = FormatException('Проверьте режим и список приложений.');

class SourceAppPolicy {
  const SourceAppPolicy.provider()
    : mode = SourceAppMode.provider,
      processes = const [];

  const SourceAppPolicy._(this.mode, this.processes);

  final SourceAppMode mode;
  final List<String> processes;

  factory SourceAppPolicy(
    SourceAppMode mode,
    List<String> processes, {
    bool? windows,
  }) {
    if (mode == SourceAppMode.provider) {
      if (processes.isNotEmpty) throw _invalid;
      return const SourceAppPolicy.provider();
    }
    if (processes.isEmpty || processes.length > 500) throw _invalid;
    final useNames = windows ?? Platform.isWindows;
    final seen = <String>{};
    for (final process in processes) {
      if (useNames) {
        validateWindowsProcessName(process);
      } else {
        // The picker checks the executable and resolves symlinks before saving.
        final rule = validateRouteRule(
          _processRule(process, 'proxy'),
          android: false,
        );
        if (!process.startsWith('/') ||
            process.contains('//') ||
            RegExp(r'^/(dev|sys|proc)(/|$)').hasMatch(process) ||
            rule['value'] != process) {
          throw _invalid;
        }
      }
      if (!seen.add(useNames ? process.toLowerCase() : process)) throw _invalid;
    }
    return SourceAppPolicy._(mode, List.unmodifiable(processes));
  }

  Map<String, Object> toJson() => {'mode': mode.name, 'processes': processes};

  factory SourceAppPolicy.fromJson(Object? raw, {bool? windows}) {
    if (raw == null) return const SourceAppPolicy.provider();
    if (raw is! Map || raw.length != 2) throw _invalid;
    final rows = raw['processes'];
    if (rows is! List ||
        rows.length > 500 ||
        rows.any((item) => item is! String)) {
      throw _invalid;
    }
    final mode = SourceAppMode.values.firstWhere(
      (mode) => mode.name == raw['mode'],
      orElse: () => throw _invalid,
    );
    return SourceAppPolicy(mode, rows.cast<String>(), windows: windows);
  }
}

RouteRule _processRule(String process, String action) => {
  'type': 'process',
  'value': process,
  'action': action,
};

// Keep the preview and the effective rules on the same side of all blocks.
int directAppInsertion(List<RouteRule> rules) =>
    rules.lastIndexWhere((rule) => rule['action'] == 'block') + 1;

RouteProfile effectiveSourceRouting(
  RouteProfile approved,
  SourceAppPolicy apps,
) {
  final rules = <RouteRule>[];
  switch (apps.mode) {
    case SourceAppMode.provider:
      return approved;
    case SourceAppMode.direct:
      final insertion = directAppInsertion(approved.rules);
      rules.addAll(approved.rules.take(insertion));
      rules.addAll(
        apps.processes.map((process) => _processRule(process, 'direct')),
      );
      rules.addAll(approved.rules.skip(insertion));
    case SourceAppMode.only:
      rules.addAll(approved.rules.where((rule) => rule['action'] == 'block'));
      rules.addAll(
        apps.processes.map((process) => _processRule(process, 'proxy')),
      );
      for (final protocol in ['tcp', 'udp']) {
        rules.add({'type': 'protocol', 'value': protocol, 'action': 'direct'});
      }
  }
  return RouteProfile(
    approved.name,
    'rules',
    routeRules(rules, android: false, stored: true),
  );
}
