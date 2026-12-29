import 'models.dart';

const providerAutoRemovalWarning =
    'Если сохранить этот список, выбор через «Авто» станет недоступен.';

/// Only these aggregates may reach the comparison UI. The downloaded rows
/// stay in a single-use callback, never in the log, clipboard or saved state.
class SubscriptionReview {
  SubscriptionReview({
    required this.current,
    required this.received,
    required this.imported,
    required this.withSni,
    required this.tcp,
    required this.xhttp,
    required this.format,
    required this.userAgentChanged,
    this.autoGroups = 0,
    this.removesAuto = false,
    this.hidden = 0,
    this.removalNotice = '',
    this.routingNotice,
    required Future<void> Function() this._onApply,
  });

  final int current;
  final int received;
  final int imported;
  final int withSni;
  final int tcp;
  final int xhttp;
  final SubscriptionFormat format;
  final bool userAgentChanged;
  final int autoGroups;
  final bool removesAuto;
  final int hidden;
  final String removalNotice;
  final String? routingNotice;

  int get duplicates => received - imported - hidden;
  bool get shrinks => imported < current;

  Future<void> Function()? _onApply;

  void discard() => _onApply = null;

  Future<void> apply() {
    final save = _onApply;
    if (save == null) {
      return Future.error(
        const FormatException('Проверьте ответ подписки ещё раз.'),
      );
    }
    discard();
    return save();
  }
}
