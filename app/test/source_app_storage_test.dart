import 'package:flutter_test/flutter_test.dart';
import 'package:velum/models.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/source_app_policy.dart';

void main() {
  const route = RouteProfile('Provider', 'global', []);
  const source = Subscription(
    id: 'source',
    url: 'https://example.org/feed',
    title: 'Source',
  );
  final approved = source.copyWith(
    replaceApproval: true,
    approvedRouting: route,
  );
  final apps = SourceAppPolicy(SourceAppMode.direct, [
    'browser.exe',
  ], windows: true);
  final configured = approved.copyWith(sourceApps: apps);

  test('only approved local storage includes a custom process list', () {
    expect(configured.toJson(local: true)['sourceApps'], apps.toJson());
    expect(configured.toJson(), isNot(contains('sourceApps')));
    expect(approved.toJson(local: true), isNot(contains('sourceApps')));
    expect(
      source.copyWith(sourceApps: apps).sourceApps.mode,
      SourceAppMode.provider,
    );
    expect(
      Subscription(
        id: source.id,
        url: source.url,
        title: source.title,
        sourceApps: apps,
      ).toJson(local: true),
      isNot(contains('sourceApps')),
    );
  });

  test(
    'metadata and suggestions preserve the choice until explicitly cleared',
    () {
      final updated = configured.copyWith(
        title: 'New',
        replaceSuggestion: true,
        suggestedRouting: route,
      );
      expect(updated.sourceApps, same(apps));
      final cleared = updated.copyWith(
        sourceApps: const SourceAppPolicy.provider(),
      );
      expect(cleared.toJson(local: true), isNot(contains('sourceApps')));
    },
  );

  test('revocation and route replacement invalidate even a supplied list', () {
    for (final next in [
      configured.copyWith(replaceApproval: true),
      configured.copyWith(
        replaceApproval: true,
        approvedRouting: const RouteProfile('Other', 'global', []),
        sourceApps: apps,
      ),
    ]) {
      expect(next.sourceApps.mode, SourceAppMode.provider);
      expect(next.sourceApps.processes, isEmpty);
      expect(next.toJson(local: true), isNot(contains('sourceApps')));
    }
  });
}
