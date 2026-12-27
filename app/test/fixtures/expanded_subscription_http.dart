import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'subscription_http.dart';

/// Both representations of one synthetic subscription, no socket fallback.
class ExpandedSubscriptionHttp extends SubscriptionHttp {
  ExpandedSubscriptionHttp(
    this.original,
    this.expanded,
    this.calls, {
    this.title = true,
    this.url = subscriptionTestUrl,
  }) : super(original);

  final String original, expanded, url;
  final List<String> calls;
  final bool title;

  @override
  Map<String, String> get responseHeaders =>
      title ? {'profile-title': 'Primary'} : {};

  @override
  Future<HttpClientRequest> getUrl(Uri target) {
    final extra = target.toString() == '$url?format=xray';
    if (!extra) expect(target.toString(), url);
    calls.add(extra ? 'full' : 'compact');
    final fixture = extra ? SubscriptionHttp(expanded) : null;
    final source = Uri.parse(subscriptionTestUrl);
    return fixture == null ? super.getUrl(source) : fixture.getUrl(source);
  }
}
