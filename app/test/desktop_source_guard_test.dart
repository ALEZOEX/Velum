import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/client.dart';
import 'package:velum/route_profiles.dart';

// A rejected deletion must never reach the local store.
class _NoWrites extends Fake implements Directory {
  @override
  Future<Directory> create({bool recursive = false}) async =>
      fail('Deletion reached storage while a retry was pending.');
}

void main() {
  test(
    'a retry queued between polls blocks deletion of approved rules',
    () async {
      var pending = false;
      final client = VelumClient(
        directory: _NoWrites(),
        daemonRequest: (method, body) async {
          expect(method, 'status');
          return {
            'state': 'disconnected',
            'profileSourceSupported': true,
            'activeRuleDigest': '',
            'connectionPending': pending,
          };
        },
      );
      addTearDown(client.dispose);
      const rules = RouteProfile('Xray', 'rules', [
        {'type': 'domain', 'action': 'direct', 'value': 'example.invalid'},
        {'type': 'protocol', 'action': 'proxy', 'value': 'tcp'},
        {'type': 'protocol', 'action': 'proxy', 'value': 'udp'},
      ]);
      client.subscriptions.add(
        Subscription(
          id: 'A',
          title: 'A',
          url: 'https://feed.invalid/a',
          suggestedRouting: rules,
          approvedRouting: rules,
        ),
      );
      client.profiles.add(
        const Profile(
          'trojan://synthetic@s.invalid:443#Node',
          'Node',
          id: 'node-A',
          subscriptionId: 'A',
        ),
      );
      await client.refresh();
      expect(client.state, 'disconnected');

      // The desktop service can receive a new request before the next UI poll.
      pending = true;
      await expectLater(client.removeSubscription('A'), throwsFormatException);
      expect(client.subscriptions.single.approvedRouting, rules);
      expect(client.profiles.single.subscriptionId, 'A');
    },
  );
}
