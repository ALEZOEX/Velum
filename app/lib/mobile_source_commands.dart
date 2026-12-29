import 'package:flutter/foundation.dart';

import 'client.dart';

/// Actions shared by the home page's subscription headers. Pass the original
/// subscription from the catalog, even when two providers have the same title.
@immutable
class MobileSourceCommands {
  const MobileSourceCommands({
    this.refresh,
    this.ping,
    this.chooseAuto,
    this.choosingId,
    this.cancelAuto,
    this.autoProgress,
    this.refreshingId,
    this.pingingId,
    this.feedbackId,
    this.feedback,
    this.cancelPing,
  });

  final ValueChanged<Subscription>? refresh;
  final ValueChanged<Subscription>? ping;
  final ValueChanged<Subscription>? chooseAuto;
  final String? choosingId;
  final VoidCallback? cancelAuto;
  final String? autoProgress;
  final String? refreshingId;
  final String? pingingId;
  final String? feedbackId;
  final String? feedback;
  final VoidCallback? cancelPing;
}
