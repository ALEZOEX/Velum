import 'dart:collection';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:velum/subscription_response.dart';

import 'fixtures/subscription_http.dart';

const _body = 'synthetic subscription';

// SubscriptionHttp delegates HttpHeaders.value to the supplied map. Model
// dart:io's exception for repeated fields, including identical repetitions.
class _Fields extends MapView<String, String> {
  _Fields(this.routing) : super(const {'profile-title': 'Synthetic'});
  final List<String>? routing;

  @override
  String? operator [](Object? key) {
    final values = routing;
    if (key != 'routing' || values == null) return super[key];
    if (values.length > 1) throw const HttpException('Repeated field');
    return values.single;
  }
}

class _Provider extends SubscriptionHttp {
  _Provider(List<String>? routing)
    : responseHeaders = _Fields(routing),
      super(_body);

  @override
  final Map<String, String> responseHeaders;
}

Future<String?> _fetch(List<String>? values, {bool fullXray = false}) async {
  final response = await fetchSubscriptionResponse(
    _Provider(values),
    Uri.parse(subscriptionTestUrl),
    'test',
    fullXray: fullXray,
  );
  expect(response.body, _body);
  expect(response.headers['profile-title'], 'Synthetic');
  return response.headers['routing'];
}

void main() {
  test('routing is optional and transported without decoding', () async {
    expect(await _fetch(null), isNull);
    for (final value in [
      'happ://routing/onadd/AA-_',
      'incy://routing/add/AA+/',
      '://routing/onadd/AQ==',
      'AQ==',
      'A' * (16 * 1024),
    ]) {
      for (final fullXray in [false, true]) {
        expect(await _fetch([value], fullXray: fullXray) == value, isTrue);
      }
    }
  });

  test(
    'unusable routing leaves an empty marker and preserves the feed',
    () async {
      for (final values in [
        ['AQ==', 'AQ=='],
        ['AQ==', 'Ag=='],
        ['AQ==,Ag=='],
        [''],
        [' '],
        ['A B'],
        ['A\tB'],
        ['A\r\nB'],
        ['A\x00B'],
        ['A\x7fB'],
        ['Aé'],
        ['A%2F'],
        ['A' * (16 * 1024 + 1)],
      ]) {
        expect(await _fetch(values) == '', isTrue);
      }
    },
  );
}
