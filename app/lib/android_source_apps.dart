import 'route_profiles.dart';

/// Local Android identities are never provider-controlled. Only the OS can
/// check whether the UID and signing certificate still belong to the app.
final class AndroidSourceApps {
  const AndroidSourceApps.inherit() : mode = 'all', identities = const {};

  AndroidSourceApps._(this.mode, this.identities);

  final String mode;
  final Map<String, String> identities;
  bool get custom => mode != 'all';
  bool get only => mode == 'only';

  static const _invalid = FormatException(
    'Проверьте выбор приложений для подписки.',
  );
  static final _package = RegExp(
    r'^[a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z][a-zA-Z0-9_]*)*$',
  );
  static final _identity = RegExp(
    r'^[0-9]{1,10}:[A-Za-z0-9+/]{43}=(?:,[A-Za-z0-9+/]{43}=)*$',
  );

  factory AndroidSourceApps(String mode, Map<String, String> apps) {
    if (mode == 'all' && apps.isEmpty) return const AndroidSourceApps.inherit();
    if ((mode != 'only' && mode != 'except') ||
        apps.isEmpty ||
        apps.length > 128 ||
        apps.entries.any(
          (e) =>
              e.key.length > 255 ||
              !_package.hasMatch(e.key) ||
              e.value.length > 2048 ||
              !_identity.hasMatch(e.value),
        )) {
      throw _invalid;
    }
    return AndroidSourceApps._(mode, Map.unmodifiable(apps));
  }

  /// A stored override must be explicit. A broken record must not silently
  /// fall back to an unrelated global allowlist on restart.
  factory AndroidSourceApps.fromJson(Object? value) {
    if (value is! Map || value.length != 2 || value['mode'] is! String) {
      throw _invalid;
    }
    final ids = value['identities'];
    if (ids is! Map ||
        ids.isEmpty ||
        ids.length > 128 ||
        ids.entries.any((e) => e.key is! String || e.value is! String)) {
      throw _invalid;
    }
    return AndroidSourceApps(
      value['mode'] as String,
      Map<String, String>.from(ids),
    );
  }

  Map<String, Object> toJson() => {'mode': mode, 'identities': identities};

  /// VpnService excludes packages outside this scope before the core sees
  /// packets. Inside an allowlist, keep provider blocks followed by the
  /// approved proxy catch-all. A provider direct rule must not leak selected
  /// applications or their DNS requests outside the tunnel.
  RouteProfile effective(RouteProfile approved) {
    if (!only) return approved;
    return RouteProfile(approved.name, 'rules', [
      for (final rule in approved.rules)
        if (rule['action'] == 'block' ||
            (rule['type'] == 'protocol' && rule['action'] == 'proxy'))
          rule,
    ]);
  }
}
