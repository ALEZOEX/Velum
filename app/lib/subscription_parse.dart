import 'dart:isolate';

import 'imports.dart';
import 'server_transport.dart';

typedef SubscriptionCounts = ({int withSni, int tcp, int xhttp});

// Keep the worker's closure independent of the client, its sockets and headers.
Future<({SubscriptionImport parsed, SubscriptionCounts? counts})>
parseFetchedSubscription(
  String body,
  String id, {
  bool preview = false,
  bool fullXray = false,
}) async {
  ({SubscriptionImport parsed, SubscriptionCounts? counts}) parse() {
    final parsed = parseSubscription(
      body,
      subscriptionId: id,
      fullXray: fullXray,
    );
    if (!preview) return (parsed: parsed, counts: null);
    var tcp = 0;
    var xhttp = 0;
    var withSni = 0;
    for (final profile in parsed.profiles) {
      final transport = serverTransport(profile).name;
      if (transport == 'TCP') tcp++;
      if (transport == 'XHTTP') xhttp++;
      if (profile.sni.isNotEmpty) withSni++;
    }
    return (parsed: parsed, counts: (withSni: withSni, tcp: tcp, xhttp: xhttp));
  }

  // This is a scheduling threshold in code units. The parser enforces bytes.
  if (body.length < 4096) return parse();
  return Isolate.run(parse);
}
