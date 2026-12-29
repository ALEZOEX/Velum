import 'route_exchange.dart';
import 'route_profiles.dart';
import 'subscription_routing.dart';

/// The empty marker represents a present but unusable field. Reject joined
/// headers, whitespace and URL escapes before any trimming or decoding.
String boundedRoutingHeader(String value) =>
    value.length > 16 * 1024 || value.contains(RegExp(r'[^A-Za-z0-9+/_=:-]'))
    ? ''
    : value;

typedef SubscriptionRoutingResult = ({
  RouteProfile? routing,
  bool unsupportedRouting,
  String? notice,
});

/// Keep a valid compact-only policy out of the expanded list. Only the
/// local explanation survives, never the header, Geo IDs or route proposal.
SubscriptionRoutingResult explainCompactRouting(
  SubscriptionRoutingResult full,
  String? compactHeader,
) {
  if (full.routing != null || full.unsupportedRouting || compactHeader == null) {
    return full;
  }
  final compact = resolveSubscriptionRouting(
    header: compactHeader,
    embedded: null,
    embeddedUnsupported: false,
  );
  if (compact.routing == null) return full;
  return (
    routing: null,
    unsupportedRouting: false,
    notice: 'Провайдер прислал правила только для короткого списка. '
        'К полному списку они не применяются.',
  );
}

/// Only the response that supplied the chosen servers may propose rules.
/// Never use the separate header to repair or override an embedded policy.
SubscriptionRoutingResult resolveSubscriptionRouting({
  required String? header,
  required RouteProfile? embedded,
  required bool embeddedUnsupported,
}) {
  if (embeddedUnsupported) {
    return (
      routing: null,
      unsupportedRouting: true,
      notice: header == null
          ? null
          : 'Встроенные правила Xray несовместимы с Velum. '
                'Правила из заголовка routing не заменяют их.',
    );
  }
  if (embedded != null || header == null) {
    return (
      routing: embedded,
      unsupportedRouting: false,
      notice: header == null
          ? null
          : 'Предложены встроенные правила Xray. '
                'Отдельный заголовок routing пропущен.',
    );
  }
  try {
    final imported = importRouting(
      'routing: ${boundedRoutingHeader(header)}',
      android: true,
      requireExplicitBypass: true,
    );
    // The strict importer requires GlobalProxy=true. Preserve it even for
    // empty lists and leave room for both final rules in the storage limit.
    final proposal = RouteProfile('Xray', 'rules', [
      ...imported.rules,
      for (final transport in ['tcp', 'udp'])
        {'type': 'protocol', 'action': 'proxy', 'value': transport},
    ]);
    return (
      routing: storedSubscriptionRouting(proposal.toJson()),
      unsupportedRouting: false,
      notice:
          'Правила из заголовка routing. '
          'Проверьте их перед включением.',
    );
  } on FormatException {
    // Never echo provider-controlled text or a parser exception in the UI.
    return (
      routing: null,
      unsupportedRouting: true,
      notice:
          'Правила из заголовка routing нельзя полностью перенести в Velum.',
    );
  }
}
