import 'dart:isolate';

import 'imports.dart';
import 'server_transport.dart';

typedef SubscriptionCounts = ({int withSni, int tcp, int xhttp});

typedef ParsedFeed = ({
  SubscriptionImport parsed,
  SubscriptionCounts? counts,
  int hidden,
});

// Keep the worker's closure independent of the client, its sockets and headers.
Future<ParsedFeed> parseFetchedSubscription(
  String body,
  String id, {
  Set<String> hiddenServers = const {},
  bool preview = false,
  bool fullXray = false,
}) async {
  ParsedFeed parse() {
    final parsed = parseSubscription(
      body,
      subscriptionId: id,
      fullXray: fullXray,
      detectXray: !fullXray,
    );
    // Validate and deduplicate the entire response before applying local
    // exclusions. Keep the provider's raw count for the review.
    final unique = parsed.profiles.length;
    if (hiddenServers.isNotEmpty) {
      parsed.profiles.removeWhere(
        (p) =>
            hiddenServers.contains(p.providerDigest) ||
            hiddenServers.contains(p.rawProviderDigest),
      );
    }
    final hidden = unique - parsed.profiles.length;
    if (!preview) return (parsed: parsed, counts: null, hidden: hidden);
    var tcp = 0;
    var xhttp = 0;
    var withSni = 0;
    for (final profile in parsed.profiles) {
      final transport = serverTransport(profile).name;
      if (transport == 'TCP') tcp++;
      if (transport == 'XHTTP') xhttp++;
      if (profile.sni.isNotEmpty) withSni++;
    }
    return (
      parsed: parsed,
      hidden: hidden,
      counts: (withSni: withSni, tcp: tcp, xhttp: xhttp),
    );
  }

  // This is a scheduling threshold in code units. The parser enforces bytes.
  if (body.length < 4096) return parse();
  return Isolate.run(parse);
}
