import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'subscription_agent.dart';
import 'subscription_format_picker.dart';
import 'subscription_privacy.dart';
import 'subscription_review.dart';

// Backups can contain arbitrary strings. Only show known aggregate counters,
// never an unchecked saved message or an address from the provider.
final _importCounts = RegExp(
  r'^Импортировано (\d{1,3}) из (\d{1,3})\. Пропущено дублей (\d{1,3})\.(?: Скрыто (\d{1,3})\.)?$',
);

String? safeImportCounts(Subscription source) =>
    _importCounts.stringMatch(source.importSummary);

// Older review dialogs saved originalOnly even when the user left the
// checkbox untouched. Keep the choice and explain how to revisit it.
String? originalOnlyHint(Subscription source, Iterable<Profile> profiles) {
  if (!source.originalOnly ||
      source.fullXray ||
      source.error.isNotEmpty ||
      source.hiddenServers.isNotEmpty ||
      source.importFormat != null &&
          source.importFormat != SubscriptionFormat.links &&
          source.importFormat != SubscriptionFormat.encodedLinks) {
    return null;
  }
  final uri = Uri.tryParse(source.url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.path.isEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment) {
    return null;
  }
  var hasVless = false;
  for (final profile in profiles) {
    if (profile.subscriptionId != source.id) continue;
    if (!profile.providerUri.startsWith('vless://')) return null;
    hasVless = true;
  }
  if (!hasVless) return null;
  const defaults = Subscription(id: '', title: '', url: '');
  return [
    'Автопоиск полного списка Xray выключен.',
    'Нажмите «Проверить ответ подписки» и выберите «Автоматически».',
    if (source.userAgent != defaults.userAgent)
      'В поле User-Agent введите ${defaults.userAgent}.',
    'Проверьте и сохраните список.',
  ].join(' ');
}

String desktopSubscriptionSummary(
  Subscription source,
  Iterable<Profile> profiles,
) {
  final counts = safeImportCounts(source);
  return [
    if (source.fullXray)
      'Источник · полный список Xray'
    else if (source.originalOnly)
      'Только исходная ссылка',
    if (originalOnlyHint(source, profiles) case final hint?) hint,
    if (source.importFormat case final format?)
      'Формат ответа · ${format.label}',
    if (counts != null) ...[
      if (source.error.isNotEmpty || source.hiddenServers.isNotEmpty)
        'Последний успешный импорт',
      counts,
    ],
  ].join('\n');
}

/// A fresh check can follow a background refresh of the same subscription.
/// Each fetched comparison stays bound to its own revision until approval.
Future<void> reviewSubscription(
  BuildContext context,
  VelumClient client,
  Subscription source, {
  bool preferFullXray = false,
}) async {
  const defaults = Subscription(id: '', title: '', url: '');
  if (client.updatingSubscriptions.contains(source.id) ||
      !client.subscriptions.contains(source)) {
    return;
  }
  Subscription? revision = source;
  void trackSource() {
    // URL-based IDs can be reused after deletion. Once the source or
    // request settings disappear, never forward this dialog's override.
    if (revision == null) return;
    revision = client.subscriptions
        .where(
          (s) =>
              s.id == source.id &&
              s.url == source.url &&
              s.userAgent == source.userAgent &&
              s.fullXray == source.fullXray &&
              s.originalOnly == source.originalOnly,
        )
        .firstOrNull;
  }

  final bool saved;
  client.addListener(trackSource);
  try {
    saved = await _showSubscriptionReview(
      context,
      customAgent: source.userAgent != defaults.userAgent,
      fullXray: source.fullXray || preferFullXray
          ? true
          : source.originalOnly
          ? false
          : null,
      existing: true,
      hasQuery: Uri.tryParse(source.url)?.hasQuery ?? false,
      previousResult: source.error.isEmpty
          ? client.discoveryMessage(source)
          : [
              'Последнее обновление отклонено.',
              safeSubscriptionReviewMessage(source.error) ??
                  'Не удалось обновить подписку.',
              if (DeclinedReply.change(source.error) != null &&
                  source.declinedReply != null)
                source.declinedReply!.summary,
            ].join('\n'),
      fetch: (agent, fullXray) {
        final current = revision;
        if (current == null) {
          throw const FormatException(
            'Подписка или её настройки изменились. Откройте проверку заново.',
          );
        }
        return client.previewSubscription(
          current,
          userAgent: agent,
          fullXray: fullXray,
          resetSourceFormat: fullXray == null,
        );
      },
    );
  } finally {
    client.removeListener(trackSource);
  }
  if (!saved || !context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    const SnackBar(content: Text('Проверенный список серверов сохранён.')),
  );
}

typedef FetchSubscriptionReview = Future<SubscriptionReview> Function(
  String?,
  bool,
);

Future<bool> showSubscriptionReview(
  BuildContext context, {
  required FetchSubscriptionReview fetch,
  bool fullXray = false,
  String? previousResult,
  required bool customAgent,
}) async => _showSubscriptionReview(
  context,
  fetch: (agent, mode) => fetch(agent, mode!),
  fullXray: fullXray,
  previousResult: previousResult,
  customAgent: customAgent,
);

Future<bool> _showSubscriptionReview(
  BuildContext context, {
  required Future<SubscriptionReview> Function(String?, bool?) fetch,
  required bool? fullXray,
  bool existing = false,
  bool hasQuery = false,
  String? previousResult,
  required bool customAgent,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (_) => _ReviewDialog(
        fetch: fetch,
        existing: existing,
        hasQuery: hasQuery,
        previousResult: previousResult,
        customAgent: customAgent,
        fullXray: fullXray,
      ),
    ) ??
    false;

class _ReviewDialog extends StatefulWidget {
  const _ReviewDialog({
    required this.fetch,
    required this.existing,
    required this.hasQuery,
    required this.previousResult,
    required this.customAgent,
    required this.fullXray,
  });

  final Future<SubscriptionReview> Function(String?, bool?) fetch;
  final String? previousResult;
  final bool? fullXray;
  final bool customAgent;
  final bool existing;
  final bool hasQuery;

  @override
  State<_ReviewDialog> createState() => _ReviewDialogState();
}

String? safeReviewFailure(Object error) {
  if (error is! FormatException) return null;
  if (error.message == 'Invalid subscription source') {
    return 'Не удалось изменить параметры ссылки для запроса Xray. '
        'Уточните ссылку у провайдера.';
  }
  return safeSubscriptionReviewMessage(error.message);
}

class _ReviewDialogState extends State<_ReviewDialog> {
  final _feedbackKey = GlobalKey();
  final _copyFeedbackKey = GlobalKey();
  SubscriptionReview? _review;
  String _agent = '';
  late bool? _fullXray = widget.fullXray;
  String? _error;
  bool _fetching = false;
  bool _saving = false;
  bool _copying = false;
  String? _copyFeedback;
  int _revision = 0;

  @override
  void dispose() {
    _review?.discard();
    super.dispose();
  }

  void _edit(String value, {bool? fullXray, bool reset = false}) {
    setState(() {
      _agent = value;
      if (reset || fullXray != null) {
        _fullXray = fullXray;
      }
      _revision++;
      _review?.discard();
      _review = null;
      _error = null;
    });
  }

  void _revealFeedback({bool copy = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final feedback = (copy ? _copyFeedbackKey : _feedbackKey).currentContext;
      if (feedback != null && ModalRoute.isCurrentOf(feedback) == true) {
        Scrollable.ensureVisible(
          feedback,
          alignmentPolicy: copy
              ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
              : ScrollPositionAlignmentPolicy.explicit,
        );
      }
    });
  }

  Future<void> _check() async {
    final route = ModalRoute.of(context)!;
    if (_fetching || _saving || _review != null || !route.isCurrent) return;
    final value = _agent.trim();
    final agent = value.isEmpty ? null : value;
    final issue = validateSubscriptionAgent(agent);
    if (issue != null) {
      setState(() => _error = issue);
      _revealFeedback();
      return;
    }
    // Keep focus inside the modal route so Escape can still dismiss it.
    FocusScope.of(context).focusedChild?.unfocus();
    final revision = _revision;
    setState(() {
      _fetching = true;
      _error = null;
    });
    try {
      final result = await widget.fetch(agent, _fullXray);
      if (!mounted || !route.isActive || revision != _revision) {
        result.discard();
        return;
      }
      _review = result;
      _copyFeedback = null;
    } catch (error) {
      if (revision == _revision) {
        _error =
            safeReviewFailure(error) ??
            'Не удалось проверить ответ. Повторите попытку.';
      }
    } finally {
      if (mounted && route.isActive) {
        setState(() => _fetching = false);
        if (revision == _revision) _revealFeedback();
      }
    }
  }

  // The format label is an enum, never a provider-supplied Content-Type.
  String _counters(SubscriptionReview review) =>
      'Ранее — ${review.current} · Получено — ${review.received}\n'
      'К импорту — ${review.imported} · Дубликаты — ${review.duplicates}\n'
      '${review.hidden == 0 ? '' : 'Скрыто — ${review.hidden}\n'}'
      'С SNI — ${review.withSni}\n'
      'TCP — ${review.tcp} · XHTTP — ${review.xhttp}\n'
      'Формат — ${review.format.label}';

  Future<void> _copy(SubscriptionReview review) async {
    if (_copying ||
        _saving ||
        review != _review ||
        !ModalRoute.of(context)!.isCurrent) {
      return;
    }
    setState(() => _copying = true);
    String message;
    try {
      await Clipboard.setData(
        ClipboardData(
          text:
              'Velum · Проверка подписки без сохранения\n${_counters(review)}',
        ),
      );
      message = 'Сводка скопирована';
    } catch (_) {
      message = 'Не удалось скопировать сводку';
    }
    if (!mounted) return;
    setState(() {
      _copying = false;
      if (review == _review) _copyFeedback = message;
    });
    if (review == _review && !_saving) _revealFeedback(copy: true);
  }

  Future<bool?> _confirmShrink(SubscriptionReview review) {
    // A second Save tap can hit the new button, even with animations off.
    final ready = Future<void>.delayed(kDoubleTapTimeout);
    return showDialog<bool>(
      context: context,
      builder: (context) {
        final route = ModalRoute.of(context)!;
        void close(bool replace) {
          if (route.isCurrent) Navigator.pop(context, replace);
        }

        return AlertDialog(
          scrollable: true,
          insetPadding: const EdgeInsets.all(16),
          title: const Text('Заменить список серверов?'),
          content: Text(
            'Было ${review.current}, останется ${review.imported}.'
            '${review.removalNotice}',
          ),
          actions: [
            TextButton(
              onPressed: () => close(false),
              child: const Text('Вернуться'),
            ),
            FutureBuilder<void>(
              future: ready,
              builder: (_, state) => FilledButton(
                onPressed: state.connectionState == ConnectionState.done
                    ? () => close(true)
                    : null,
                child: const Text('Заменить список'),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _apply(SubscriptionReview review) async {
    final route = ModalRoute.of<bool>(context)!;
    if (_saving || review != _review || !route.isCurrent) return;
    if (review.shrinks) {
      final confirmed = await _confirmShrink(review);
      if (!mounted ||
          !route.isCurrent ||
          review != _review ||
          confirmed != true) {
        return;
      }
    }
    setState(() => _saving = true);
    try {
      await review.apply();
    } catch (error) {
      if (!mounted || !route.isActive) return;
      setState(() {
        _saving = false;
        _review = null;
        _error =
            safeReviewFailure(error) ??
            'Не удалось сохранить серверы. Проверьте ответ ещё раз.';
      });
      _revealFeedback();
      return;
    }
    if (!mounted || !route.isActive) return;
    if (route.isCurrent) {
      Navigator.pop(context, true);
    } else {
      Navigator.of(context).removeRoute(route, true);
    }
  }

  void _cancel() {
    if (_saving || !ModalRoute.of(context)!.isCurrent) return;
    _review?.discard();
    Navigator.pop(context, false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final review = _review;
    final warning = TextStyle(color: theme.colorScheme.error);
    const buttonStyle = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size.square(48)),
      visualDensity: VisualDensity.standard,
    );
    return PopScope<bool>(
      // Check synchronously even if Back arrives before the next build.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _cancel();
      },
      child: Dialog(
        // Let EditableText scroll the caret using the final keyboard inset.
        insetAnimationDuration: Duration.zero,
        insetPadding: const EdgeInsets.all(16),
        child: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    'Проверить ответ',
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                if (widget.previousResult case final previous?) Text(previous),
                const Text(
                  'Запрос уйдёт провайдеру по HTTPS. До сохранения список не изменится.',
                ),
                TextField(
                  enabled: !_saving,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  onChanged: _edit,
                  decoration: const InputDecoration(
                    labelText: 'User-Agent',
                    constraints: BoxConstraints(minHeight: 48),
                  ),
                ),
                Text(
                  widget.customAgent
                      ? 'Пустое поле сохранит ваш прежний User-Agent.'
                      : 'Заполняйте только по инструкции провайдера.',
                  style: theme.textTheme.bodySmall,
                ),
                SubscriptionFormatPicker(
                  value: _fullXray,
                  allowAutomatic: widget.existing,
                  onChanged: _saving
                      ? null
                      : (mode) => _edit(
                          _agent,
                          fullXray: mode,
                          reset: mode == null,
                        ),
                ),
                Text(switch (_fullXray) {
                  true when widget.hasQuery =>
                    'Параметр format=xray может нарушить подпись ссылки. '
                        'Провайдер может отклонить запрос.',
                  true =>
                    'Запрос с format=xray. Правила требуют подтверждения.',
                  false =>
                    'Читаем все данные по ссылке без дополнительных запросов.',
                  null when widget.hasQuery => 'Ссылка с параметрами. Прочитаем ответ без изменения адреса.',
                  null => 'Если провайдер прислал ссылки VLESS, можем запросить полный список Xray.',
                }, style: theme.textTheme.bodySmall),
                OutlinedButton(
                  style: buttonStyle,
                  onPressed: _fetching || review != null ? null : _check,
                  child: Text(_fetching ? 'Проверяем…' : 'Проверить'),
                ),
                if (_error != null)
                  Semantics(
                    key: _feedbackKey,
                    liveRegion: true,
                    child: Text(_error!, style: warning),
                  )
                else if (review != null) ...[
                  Semantics(
                    key: _feedbackKey,
                    liveRegion: true,
                    child: Text(_counters(review)),
                  ),
                  if (review.routingNotice case final notice?) Text(notice),
                  if (!review.shrinks && review.removalNotice.isNotEmpty)
                    Text(review.removalNotice.trim()),
                  if (review.removesAuto)
                    const Text(providerAutoRemovalWarning),
                  if (review.autoGroups > 0 && !review.removesAuto)
                    const Text(
                      'Серверы из групп «Авто» учтены без повторов. '
                      'На Android для выбора по задержке нажмите «Автоподбор» на главной.',
                    ),
                  if (review.duplicates > 0)
                    const Text(
                      'При импорте Velum объединит повторяющиеся записи.',
                    ),
                  if (review.received < review.current)
                    const Text(
                      'Уже в ответе меньше записей, чем в прежнем списке.',
                    ),
                  if (review.shrinks)
                    const Text(
                      'Фильтр отображения на импорт не влияет. '
                      'Чтобы оставить прежний список, нажмите «Отмена».',
                    ),
                  if (review.userAgentChanged)
                    Text(
                      'Новый User-Agent сохранится для следующих обновлений.',
                      style: warning,
                    ),
                  ElevatedButton.icon(
                    style: buttonStyle,
                    onPressed: _copying || _saving ? null : () => _copy(review),
                    icon: const Icon(Icons.copy),
                    label: const Text('Скопировать сводку проверки'),
                  ),
                  if (_copyFeedback != null)
                    Semantics(
                      key: _copyFeedbackKey,
                      liveRegion: true,
                      child: Text(_copyFeedback!),
                    ),
                  if (review.shrinks)
                    Text(
                      'После сохранения серверов станет меньше — '
                      '${review.imported} вместо ${review.current}.',
                      style: warning,
                    ),
                  FilledButton(
                    style: buttonStyle,
                    onPressed: _saving ? null : () => _apply(review),
                    child: Text(_saving ? 'Сохраняем…' : 'Сохранить'),
                  ),
                ],
                TextButton(
                  style: buttonStyle,
                  onPressed: _saving ? null : _cancel,
                  child: const Text('Отмена'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
