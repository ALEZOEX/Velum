import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/route_feeds.dart';
import 'package:velum/route_profiles.dart';
import 'package:velum/client.dart';

void main() {
  test('only explicit HTTPS URLs and known profile names are stored', () {
    for (final value in [
      'https://',
      'https://u:pw@test.invalid',
      'http://example.org',
      'https://a.org#x',
      'https://a.org:99999',
      'file:///tmp/x',
      'https://a.org\n',
    ]) {
      expect(() => routeFeedUrl(value), throwsFormatException);
    }
    const routing = RoutingProfiles(RouteProfile('old', 'global', []), []);
    expect(
      () => validateRouteFeeds({'other': 'https://test.invalid'}, routing),
      throwsFormatException,
    );
  });

  test(
    'backup rejects long encoded URLs before replacing working settings',
    () async {
      final dir = await Directory.systemTemp.createTemp('velum-feed-size');
      final client = VelumClient(directory: dir);
      addTearDown(() async {
        client.dispose();
        await dir.delete(recursive: true);
      });
      final url = 'https://test.invalid/${'я' * 700}';
      final shorter = routeFeedUrl('https://test.invalid/профиль');
      expect(routeFeedUrl(shorter.toString()), shorter);
      await client.saveSettings({
        'routeFeeds': {defaultRouteProfile: shorter.toString()},
      });
      final before = client.exportBackup();
      final data = jsonDecode(before);
      data['settings']['routeFeeds'][defaultRouteProfile] = url;
      await expectLater(
        client.restoreBackup(jsonEncode(data)),
        throwsFormatException,
      );
      expect(client.exportBackup(), before);
      expect(() => routeFeedUrl(url), throwsFormatException);
      expect(
        () => routeFeedUrl(Uri.parse(url).toString()),
        throwsFormatException,
      );
    },
  );

  test('reject redirects, oversized and invalid UTF-8 responses', () async {
    await expectLater(
      readRoutingResponse(302, const Stream.empty()),
      throwsFormatException,
    );
    await expectLater(
      readRoutingResponse(200, Stream.value([255])),
      throwsFormatException,
    );
    await expectLater(
      readRoutingResponse(
        200,
        Stream.fromIterable([
          List.filled(1024 * 1024, 65),
          [66],
        ]),
      ),
      throwsFormatException,
    );
    expect(
      await readRoutingResponse(
        200,
        Stream.fromIterable([
          [208],
          [175],
        ]),
      ),
      'Я',
    );
  });

  test('alpha.4 settings migrate with no subscriptions, private URLs never enter a route export or service payload', () async {
    final dir = await Directory.systemTemp.createTemp('velum-feed');
    late Map<String, dynamic> request;
    final client = VelumClient(
      directory: dir,
      daemonRequest: (method, body) async {
        expect(method, 'connect');
        request = body!;
        return {'state': 'running'};
      },
    );
    addTearDown(() async {
      client.dispose();
      await dir.delete(recursive: true);
    });
    await client.importText('socks5://example.org:443');
    final backup = jsonDecode(client.exportBackup());
    backup['settings'].remove('routeFeeds');
    backup['settings'].remove('geoAutoUpdate');
    await client.restoreBackup(jsonEncode(backup));
    expect(client.routeFeeds, isEmpty);
    expect(client.profiles.single.uri, contains('example.org'));
    expect(client.settings['geoAutoUpdate'], isFalse);
    const profile = RouteProfile('Policy', 'rules', []);
    const feed = 'https://test.invalid/secret';
    await client.saveSettings({
      'routeProfiles': [profile.toJson()],
      'routeFeeds': {'Policy': feed},
    });
    await client.restoreBackup(client.exportBackup());
    final current = RoutingProfiles.read(client.settings, android: false);
    expect(client.routeFeeds['Policy'], feed);
    expect(current.others.single.export(), isNot(contains('secret')));
    await client.reconnect();
    expect(jsonEncode(request), isNot(contains('secret')));
  });
}
