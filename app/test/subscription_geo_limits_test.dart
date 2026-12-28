import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/route_dataset.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/subscription_routing.dart';

void main() {
  for (final (limit, size) in [(8, 1024), (4, 2 * 1024 * 1024)]) {
    test(
      'a rescan cannot expand an automatic batch of $limit × $size bytes',
      () async {
        final names = [for (var i = 0; i <= limit; i++) 'base$i'];
        final ids = names.map((name) => 'geosite:$name').toList();
        final source = Subscription(
          id: 'one',
          url: 'https://test.invalid/source',
          title: 'Source',
          suggestedRouting: RouteProfile('Xray', 'rules', [
            for (final name in names)
              {'action': 'block', 'type': 'geosite', 'value': name},
          ]),
        );
        final installed = {ids.last};
        final attempts = <String>[];
        final queue = SubscriptionGeoQueue(
          current: (_) => source,
          changed: () {},
          entries: () => RouteDataset.parse({
            'entries': [
              for (final id in ids)
                {
                  'id': id,
                  'size': size,
                  'count': 1,
                  'version': GeoRevision.standard.version,
                  'sha256': 'a' * 64,
                  'installed': installed.contains(id),
                },
            ],
          }),
          load: ({String? install}) async {
            if (install == null) return;
            attempts.add(install);
            installed.add(install);
            // The first post-install scan discovers another missing file.
            if (install == ids.first) installed.remove(ids.last);
          },
        );

        await queue.prepare(source, automatic: true);
        expect(attempts, ids.take(limit));
        expect(
          queue.error(source.id),
          'Для большого набора подтвердите загрузку.',
        );
        expect(queue.busy(source.id), isFalse);

        await queue.prepare(source, automatic: false);
        expect(attempts, ids);
        expect(queue.error(source.id), isEmpty);
        expect(source.approvedRouting, isNull);
      },
    );
  }
}
