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
    this.originalRouting,
    this.expandedRouting,
  }) : super(original);

  final String original, expanded, url;
  final List<String> calls;
  final bool title;
  final String? originalRouting;
  final String? expandedRouting;

  @override
  Map<String, String> get responseHeaders => {
    if (title) 'profile-title': 'Primary',
    if (originalRouting case final value?) 'routing': value,
  };

  @override
  Future<HttpClientRequest> getUrl(Uri target) {
    final extra = target.toString() == '$url?format=xray';
    if (!extra) expect(target.toString(), url);
    calls.add(extra ? 'full' : 'compact');
    final fixture = extra ? _FullReply(expanded, expandedRouting) : null;
    final source = Uri.parse(subscriptionTestUrl);
    return fixture == null ? super.getUrl(source) : fixture.getUrl(source);
  }
}

class _FullReply extends SubscriptionHttp {
  _FullReply(super.body, this.routing);
  final String? routing;
  @override
  Map<String, String> get responseHeaders => {
    if (routing case final value?) 'routing': value,
  };
}
