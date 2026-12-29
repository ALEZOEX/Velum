import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'arena_icons.dart';
import 'arena_style.dart';
import 'client.dart';
import 'desktop_qr.dart';
import 'import_preview.dart';
import 'imports.dart' show XrayServerFile, unwrapImport;
import 'mobile_private_screen.dart';
import 'mobile_qr_import.dart';
import 'mobile_source_labels.dart';
import 'mobile_subscription_routing.dart';
import 'profile_file.dart';
import 'subscription_agent.dart';
import 'subscription_review_dialog.dart';
import 'wireguard.dart';

/// Return a closer scoped to this result, so a stale action cannot dismiss
/// another import that arrived later.
typedef ShowImportReceipt = VoidCallback Function(
  Widget body,
  Duration duration,
);

Future<bool?> showArenaImport(
  BuildContext context,
  VelumClient client, {
  bool scan = false,
  bool paste = false,
  bool camera = false,
  ValueChanged<String>? onOpenSource,
  ShowImportReceipt? onReceipt,
}) => showDialog<bool>(
  context: context,
  barrierColor: Colors.black.withValues(alpha: .75),
  builder: (_) {
    final dialog = ArenaImport(
      client: client,
      scan: scan,
      paste: paste,
      camera: camera,
      onOpenSource: onOpenSource,
      onReceipt: onReceipt,
    );
    return client.androidVpn ? mobilePrivateScreen(dialog) : dialog;
  },
);

class ArenaImport extends StatefulWidget {
  const ArenaImport({
    super.key,
    required this.client,
    this.scan = false,
    this.paste = false,
    this.camera = false,
    this.onOpenSource,
    this.onReceipt,
  }) : assert(!paste || !camera);
  final VelumClient client;
  final bool scan;
  final bool paste;
  final bool camera;
  final ValueChanged<String>? onOpenSource;
  final ShowImportReceipt? onReceipt;
  @override
  State<ArenaImport> createState() => _ArenaImportState();
}

class _ArenaImportState extends State<ArenaImport> {
  final input = TextEditingController();
  final name = TextEditingController();
  final _failureKey = GlobalKey();
  String? error;
  String? wireGuard;
  String? userAgent;
  static const defaults = Subscription(id: '', title: '', url: '');
  bool savedCustomAgent = false;
  bool resetAgent = false;
  bool fromFile = false;
  bool? fullXray;
  bool resetSourceFormat = false;

  String draft = '';
  int revision = 0;
  XrayServerFile? serverFile;
  ImportPreview? preview;
  Timer? previewTimer;

  void capture(String value, {bool file = false}) {
    if (busy) return;
    input.clear();
    updateDraft(value, file: file);
  }

  // Keep complete pasted payloads out of the controller, undo history and
  // semantics tree. A new paste replaces the hidden draft.
  TextEditingValue filter(TextEditingValue old, TextEditingValue next) {
    // A final IME edit can arrive before readOnly reaches the platform.
    if (busy) return old;
    final selection = old.selection;
    final inserted =
        next.text.length -
        old.text.length +
        (selection.isValid ? selection.end - selection.start : 0);
    // Short plain edits can be partial words from an IME. Even the shortest
    // supported Base64 profile spans at least three groups of four.
    final pasted =
        inserted > 1 &&
        (next.text.length >= 12 || next.text.contains(RegExp(r'[:{\[]')));
    updateDraft(next.text, typing: !pasted);
    return pasted || draft.isEmpty ? TextEditingValue.empty : next;
  }

  void updateDraft(String value, {bool typing = false, bool file = false}) {
    previewTimer?.cancel();
    ++revision;
    final secret = isWireGuardText(value);
    setState(() {
      serverFile = null;
      error = secret && mobile ? wireGuardFileOnly : null;
      wireGuard = secret && !mobile ? value : null;
      userAgent = null;
      savedCustomAgent = false;
      resetAgent = false;
      fromFile = file;
      fullXray = null;
      resetSourceFormat = false;
      draft = secret ? '' : value;
      preview = null;
    });
    if (draft.trim().isEmpty) return;
    if (typing) {
      previewTimer = Timer(
        const Duration(milliseconds: 300),
        () => inspect(value),
      );
    } else {
      inspect(value);
    }
  }

  Future<void> inspect(String value) async {
    ImportPreview result;
    final ticket = revision;
    XrayServerFile? extracted;
    try {
      final parsed = await parseImportDraft(value, fromFile: fromFile);
      if (!mounted || ticket != revision) return;
      if (parsed is XrayServerFile) extracted = parsed;
      result = parsed == null
          ? ImportPreview.subscription
          : ImportPreview.local(parsed, widget.client.profiles);
    } catch (_) {
      result = ImportPreview.invalid;
    }
    if (!mounted || ticket != revision) return;
    if (result.remote && !fromFile) {
      final id = 'sub-${stableId(unwrapImport(value))}';
      final saved = widget.client.subscriptions
          .where((s) => s.id == id)
          .firstOrNull;
      savedCustomAgent = saved != null && saved.userAgent != defaults.userAgent;
      if (saved != null && (saved.fullXray || saved.originalOnly)) {
        fullXray ??= saved.fullXray;
      }
    }
    setState(() {
      serverFile = extracted;
      preview = result;
    });
  }

  bool busy = false;
  bool picking = false;
  bool _readingClipboard = false;
  bool get mobile => widget.client.androidVpn;
  @override
  void initState() {
    super.initState();
    if (mobile && widget.paste != widget.camera) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || revision != 0) return;
        unawaited(widget.camera ? pickProtected(camera: true) : _paste());
      });
    } else if (widget.scan && !mobile) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) pickProtected();
      });
    }
  }

  @override
  void dispose() {
    previewTimer?.cancel();
    input.dispose();
    name.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final route = ModalRoute.of(context);
    final ticket = revision;
    bool current() =>
        mounted &&
        !busy &&
        !picking &&
        ticket == revision &&
        route?.isCurrent == true;
    if (_readingClipboard || !current()) return;
    _readingClipboard = true;
    String? value;
    try {
      value = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    } catch (_) {
      // Platform errors may contain the clipboard payload.
    } finally {
      _readingClipboard = false;
    }
    if (!current()) return;
    if (value == null || (mobile && value.trim().isEmpty)) {
      setState(() {
        error = value == null
            ? 'Не удалось прочитать буфер обмена.'
            : 'В буфере обмена нет текста.';
      });
      return;
    }
    capture(value);
  }

  Future<bool> pickWireGuard() async {
    final route = ModalRoute.of(context);
    bool current() => mounted && route?.isCurrent == true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('WireGuard'),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'UDP · один пир · IP-адрес',
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
            const SizedBox(height: 12),
            const Text(
              'Выберите локальный .conf в UTF-8 до 64 КиБ. В файле есть закрытый ключ. '
              'Velum сохранит его в данных приложения. Не передавайте файл другим.',
            ),
            const SizedBox(height: 12),
            const Text(
              'Для подключения нужны IPv6 и режим «Все приложения» без прямых правил и исключений. '
              'DNS берётся из файла. Трафик вне AllowedIPs блокируется.',
            ),
          ],
        ),
        actions: [
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Выбрать .conf'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
        ],
      ),
    );
    if (confirmed != true || !current()) return false;
    return widget.client.importWireGuardFile(current: current);
  }

  Future<void> pickProtected({bool camera = false, bool wg = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final imported = wg
          ? await pickWireGuard()
          : await importMobileQr(
              context,
              widget.client,
              camera: camera,
              readDesktopFile: mobile ? null : pickDesktopQr,
            );
      if (imported && mounted && ModalRoute.of(context)?.isCurrent == true) {
        final client = widget.client;
        final ready = wg && !client.running && !client.profileSelectionLocked;
        if (!wg && mobile) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(
              const SnackBar(
                content: Text(
                  'Импорт из QR-кода завершён. Откройте «Серверы».',
                ),
              ),
            );
        } else if (wg && !ready) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Профиль WireGuard добавлен в «Серверы».'),
            ),
          );
        }
        Navigator.pop(context, ready);
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is FormatException
              ? e.message
              : wg
              ? 'Не удалось импортировать WireGuard.'
              : 'Не удалось импортировать QR-код.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String?> pickDesktopQr() async {
    final file = await openFile(
      acceptedTypeGroups: [
        XTypeGroup(
          label: 'QR изображение',
          extensions: Platform.isWindows
              ? ['png']
              : ['png', 'jpg', 'jpeg', 'webp'],
        ),
      ],
    );
    if (file == null || !mounted) return null;
    return readDesktopQr(file.path);
  }

  Future<void> pick() async {
    if (busy || picking) return;
    picking = true;
    final ticket = revision;
    final route = ModalRoute.of(context);
    bool current() =>
        mounted && !busy && ticket == revision && route?.isCurrent == true;
    try {
      final value = await pickProfileFile(android: mobile);
      if (value != null && current()) capture(value, file: true);
    } catch (e) {
      if (current()) {
        capture('');
        setState(
          () => error = e is FormatException
              ? e.message
              : 'Не удалось прочитать файл.',
        );
      }
    } finally {
      picking = false;
    }
  }

  String _subscriptionFailure(FormatException failure) {
    final message = failure.message;
    final issue = validateSubscriptionAgent(userAgent?.trim());
    if (issue != null && message == issue) return issue;
    if (message == 'Лимит — 100 подписок.' ||
        message == 'Подписка изменилась во время загрузки. Повторите импорт.') {
      return message;
    }
    return safeReviewFailure(failure) ??
        'Не удалось импортировать подписку. Проверьте ссылку и формат ответа.';
  }

  Future<void> submit() async {
    if (busy || picking || (preview == null && wireGuard == null)) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final submitted = draft;
      final remote = preview?.remote == true;
      // Character-by-character IME input bypasses paste masking. Keep it
      // out of the read-only editor while waiting for the provider. The
      // private draft remains available for a retry if the request fails.
      if (mobile && input.text.isNotEmpty) input.clear();
      final title = name.text.trim().isEmpty ? null : name.text.trim();
      final config = wireGuard;
      final servers = serverFile;
      if (config != null) {
        await widget.client.importWireGuard(config, title: title);
      } else if (servers != null) {
        await widget.client.importXrayServers(servers);
      } else {
        final value = remote ? userAgent?.trim() : null;
        // Null preserves the saved identity. Discovery needs the default one.
        final agent = value != null && value.isNotEmpty
            ? value
            : resetAgent
            ? defaults.userAgent
            : null;
        final issue = validateSubscriptionAgent(agent);
        if (issue != null) throw FormatException(issue);
        await widget.client.importText(
          submitted,
          title: title,
          userAgent: agent,
          fullXray: fullXray,
          resetSourceFormat: resetSourceFormat && fullXray == null,
        );
      }
      if (!mounted) return;
      final summary = widget.client.lastImportSummary;
      final client = widget.client;
      final nav = Navigator.of(context);
      final subId = client.supportsSubscriptionRouting && remote
          ? 'sub-${stableId(unwrapImport(submitted))}'
          : null;
      final sub = subId == null
          ? null
          : client.subscriptions.where((s) => s.id == subId).firstOrNull;
      final closing = mobile ? ModalRoute.of(context) : null;
      final messenger = ScaffoldMessenger.of(context);
      final receipt = mobile ? widget.onReceipt : null;
      VoidCallback dismiss = () => messenger.hideCurrentSnackBar();
      Widget? notice;
      var timeout = const Duration(seconds: 4);
      var detailed = false;
      var partial = false;
      if ((mobile || remote) && summary.isNotEmpty) {
        final discovery = mobile && sub != null
            ? client.discoveryMessage(sub)
            : null;
        final open =
            mobile &&
                sub != null &&
                (client.subscriptions.length > 1 ||
                    client.profiles
                            .elementAtOrNull(client.selected)
                            ?.subscriptionId !=
                        sub.id)
            ? widget.onOpenSource
            : null;
        Widget feedback = Text(summary);
        if (sub != null && (discovery != null || open != null)) {
          detailed = true;
          partial = discovery != null && !sub.fullXray;
          timeout = Duration(seconds: partial ? 18 : 10);
          final colors = Theme.of(context).colorScheme;
          final button = TextButton.styleFrom(
            foregroundColor: receipt == null
                ? colors.onInverseSurface
                : colors.primary,
            minimumSize: const Size.square(48),
          );
          feedback = ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .65,
            ),
            child: SingleChildScrollView(
              primary: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (open != null)
                    Text(
                      mobileSourceLabels(client.subscriptions)[sub.id]!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  if (discovery == null)
                    Text(summary)
                  else
                    // Expose the result and its reason as one announcement.
                    Text([?safeImportCounts(sub), discovery].join('\n')),
                  if (discovery != null && !sub.fullXray)
                    TextButton(
                      style: button,
                      onPressed: () {
                        if (!nav.mounted || nav.overlay == null) return;
                        if (!messenger.mounted) return;
                        dismiss();
                        final updating = client.updatingSubscriptions.contains(
                          sub.id,
                        );
                        if (updating || !client.subscriptions.contains(sub)) {
                          messenger.showSnackBar(
                            SnackBar(
                              content: Text(
                                updating
                                    ? 'Подписка обновляется. После обновления повторите проверку в карточке подписки в разделе «Подписки».'
                                    : 'Подписка изменилась или удалена. Если она есть в разделе «Подписки», откройте её карточку и повторите проверку.',
                              ),
                              duration: const Duration(seconds: 10),
                            ),
                          );
                          return;
                        }
                        unawaited(
                          reviewSubscription(
                            nav.overlay!.context,
                            client,
                            sub,
                            preferFullXray: true,
                          ),
                        );
                      },
                      child: const Text('Проверить полный список'),
                    ),
                  if (open != null)
                    TextButton(
                      style: button,
                      onPressed: () {
                        if (!messenger.mounted) return;
                        dismiss();
                        open(sub.id);
                      },
                      child: const Text('Открыть серверы подписки'),
                    ),
                ],
              ),
            ),
          );
        }
        notice = feedback;
      }
      nav.pop();
      // Announce the result only once Android can see the underlying screen.
      // Navigator.pop starts the animation but leaves the dialog barrier up.
      if (closing != null) await closing.completed;
      if (!nav.mounted || !messenger.mounted) return;
      if (notice != null) {
        messenger.hideCurrentSnackBar();
        if (detailed && receipt != null) {
          dismiss = receipt(notice, timeout);
        } else {
          messenger.showSnackBar(
            SnackBar(
              content: notice,
              showCloseIcon: partial,
              duration: timeout,
            ),
          );
        }
      }
      if (sub != null &&
          sub.suggestedRouting != null &&
          sub.approvedRouting == null &&
          nav.overlay != null) {
        unawaited(showSubscriptionRouting(nav.overlay!.context, client, sub));
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          error = e is FormatException
              ? preview?.remote == true
                    ? _subscriptionFailure(e)
                    : e.message
              : 'Не удалось импортировать данные.';
          busy = false;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final feedback = _failureKey.currentContext;
          if (feedback != null) Scrollable.ensureVisible(feedback);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final acid = colors.primary;
    final summary = preview;
    final isSub = summary?.remote == true;
    final detected =
        wireGuard != null ||
        (summary != null && summary != ImportPreview.invalid);
    final pending = summary == null && draft.trim().isNotEmpty;
    return Dialog(
      backgroundColor: colors.dialogSurface,
      insetPadding: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: Color(0x38a855f7)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 448),
        child: _ImportContents(
          pinActions: mobile && isSub,
          actions: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton(
                onPressed: busy || (summary == null && wireGuard == null)
                    ? null
                    : submit,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                  shape: const StadiumBorder(),
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                child: Text(
                  busy
                      ? 'Добавление...'
                      : wireGuard != null
                      ? 'Добавить WireGuard'
                      : serverFile != null
                      ? 'Добавить только серверы'
                      : isSub
                      ? 'Добавить провайдера'
                      : 'Добавить сервер',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(context),
                child: const Text('Отмена', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: const Color(0x4dc084fc),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: acid.withValues(alpha: .1),
                      border: Border.all(
                        color: acid.withValues(alpha: .45),
                        width: 2,
                      ),
                    ),
                    child: Center(
                      child: ArenaGlyph('Link2', size: 20, color: acid),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Добавить',
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.isDark
                                ? const Color(0xffb5a1cc)
                                : colors.onSurfaceVariant,
                          ),
                        ),
                        Text(
                          mobile ? 'Сервер или подписку' : 'Провайдер',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            color: acid,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Tooltip(
                    message: 'Закрыть импорт',
                    excludeFromSemantics: true,
                    child: IconButton(
                      onPressed: busy ? null : () => Navigator.pop(context),
                      icon: Semantics(
                        label: 'Закрыть импорт',
                        child: const ArenaGlyph('X'),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (!mobile || summary != null || pending) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: colors.isDark
                        ? const Color(0xa00d061a)
                        : colors.surfaceContainerLowest,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: detected
                          ? acid.withValues(alpha: .45)
                          : const Color(0x38a855f7),
                    ),
                  ),
                  child: Row(
                    children: [
                      ArenaGlyph(
                        detected ? 'Check' : 'Sparkles',
                        color: detected
                            ? acid
                            : colors.isDark
                            ? const Color(0xffc084fc)
                            : colors.secondary,
                        size: 20,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (summary == null)
                              Text(
                                'Определение типа',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: colors.isDark
                                      ? const Color(0xffb5a1cc)
                                      : colors.onSurfaceVariant,
                                ),
                              ),
                            Text(
                              summary?.title ??
                                  (detected
                                      ? 'Тип определён'
                                      : pending
                                      ? 'Проверяем данные…'
                                      : 'Ожидание ссылки'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: detected
                                    ? acid
                                    : colors.isDark
                                    ? const Color(0xffe9d5ff)
                                    : colors.onSurface,
                              ),
                            ),
                            if (summary != null && summary.detail.isNotEmpty)
                              Text(
                                summary.detail,
                                style: const TextStyle(fontSize: 12),
                              ),
                            if (summary?.warning case final warning?)
                              Text(
                                warning,
                                style: TextStyle(
                                  color: colors.isDark
                                      ? const Color(0xfffcd34d)
                                      : colors.warningInk,
                                  fontSize: 12,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (summary == null)
                        Text(
                          wireGuard == null ? 'AUTO' : 'WG',
                          style: TextStyle(
                            color: acid,
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Ссылка',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => capture(''),
                    child: const Text(
                      'Очистить',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
              if (wireGuard != null)
                const Text(
                  '$wireGuardHint\nКлючи хранятся в локальном профиле и полной резервной копии. Не передавайте эти файлы.',
                )
              else
                TextField(
                  inputFormatters: [TextInputFormatter.withFunction(filter)],
                  key: const ValueKey('arena-import-input'),
                  controller: input,
                  minLines: 3,
                  maxLines: 5,
                  enableSuggestions: false,
                  autocorrect: false,
                  enableIMEPersonalizedLearning: false,
                  readOnly: busy,
                  style: TextStyle(
                    fontFamily: 'ArenaMono',
                    color: acid,
                    fontSize: 12,
                  ),
                  decoration: InputDecoration(
                    hintText: input.text.isEmpty && draft.isNotEmpty
                        ? 'Данные скрыты. Вставьте новые для замены.'
                        : mobile
                        ? 'https://sub..../ваш-ключ или vless://...'
                        : 'Ссылка или WireGuard .conf',
                  ),
                ),
              const SizedBox(height: 12),
              Row(
                children: [
                  for (final item in [
                    ('ClipboardPaste', 'Вставить'),
                    ('FileText', 'Файл'),
                    ('ScanLine', mobile ? 'QR из файла' : 'Сканировать'),
                  ])
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: OutlinedButton(
                          onPressed: busy
                              ? null
                              : () async {
                                  if (item.$1 == 'ClipboardPaste') {
                                    await _paste();
                                  } else if (item.$1 == 'ScanLine') {
                                    await pickProtected();
                                  } else {
                                    await pick();
                                  }
                                },
                          style: OutlinedButton.styleFrom(
                            minimumSize: mobile ? const Size(0, 48) : null,
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 2,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              ArenaGlyph(item.$1, size: 14, color: acid),
                              const SizedBox(width: 5),
                              Flexible(
                                child: Text(
                                  item.$2,
                                  style: const TextStyle(fontSize: 11),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              if (mobile && !isSub) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    onPressed: busy ? null : () => pickProtected(camera: true),
                    icon: const Icon(Icons.qr_code_scanner),
                    label: const Text('Сканировать камерой'),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                  onPressed: busy ? null : () => pickProtected(wg: true),
                  icon: const Icon(Icons.vpn_key_outlined),
                  label: const Text('WireGuard · .conf'),
                ),
              ],
              if (!mobile || isSub) ...[
                const SizedBox(height: 14),
                const Text(
                  'Название (опционально)',
                  style: TextStyle(fontSize: 12),
                ),
                const SizedBox(height: 6),
                TextField(
                  controller: name,
                  style: const TextStyle(fontSize: 12),
                  decoration: const InputDecoration(
                    hintText: 'Определится автоматически',
                  ),
                ),
              ],
              if (isSub && !fromFile)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text('Полный список Xray'),
                  subtitle: switch (fullXray) {
                    true when widget.client.supportsSubscriptionRouting =>
                      const Text(
                        'Запрос с format=xray для VLESS. Загрузим недостающие '
                        'геобазы. Правила включаются с вашего согласия.',
                      ),
                    true => const Text(
                      'Запрос с format=xray. Только серверы VLESS. '
                      'DNS и маршруты останутся вашими. '
                      'Автоподбор выполняет Velum.',
                    ),
                    null
                        when widget.client.supportsSubscriptionRouting &&
                            userAgent == null =>
                      const Text(
                        'По умолчанию ищем серверы и «Авто». Для VLESS '
                        'проверим расширенный список '
                        'и загрузим недостающие геобазы. Правила включаются '
                        'с вашего согласия.',
                      ),
                    null when userAgent == null => const Text(
                      'По умолчанию ищем серверы и «Авто». Для VLESS '
                      'проверим расширенный '
                      'список Xray. DNS и маршруты останутся вашими.',
                    ),
                    false => const Text('Только исходная ссылка'),
                    _ => null,
                  },
                  value: fullXray ?? false,
                  onChanged: busy
                      ? null
                      : (value) => setState(() => fullXray = value == true),
                ),
              if (isSub && !fromFile && fullXray != true && userAgent == null)
                TextButton(
                  onPressed: busy
                      ? null
                      : () => setState(() {
                          resetSourceFormat = fullXray == false;
                          fullXray = resetSourceFormat ? null : false;
                          if (resetSourceFormat && savedCustomAgent) {
                            resetAgent = true;
                          }
                        }),
                  child: Text(
                    fullXray == null
                        ? 'Запрашивать только исходную ссылку'
                        : 'Включить поиск расширенного списка',
                  ),
                ),
              if (isSub) ...[
                const SizedBox(height: 8),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    minimumSize: const Size.fromHeight(48),
                  ),
                  onPressed: busy
                      ? null
                      : () => setState(() {
                          error = null;
                          if (userAgent != null && savedCustomAgent) {
                            resetAgent = true;
                          }
                          userAgent = userAgent == null ? '' : null;
                        }),
                  icon: Icon(
                    userAgent == null ? Icons.expand_more : Icons.expand_less,
                  ),
                  label: Text(
                    userAgent == null
                        ? 'Указать User-Agent'
                        : 'Сбросить User-Agent',
                  ),
                ),
                if (savedCustomAgent && userAgent == null)
                  Text(
                    resetAgent
                        ? 'При добавлении вернём стандартный User-Agent Velum.'
                        : 'Сохранён свой User-Agent. Для автоматического поиска '
                              'расширенного списка нужен стандартный User-Agent Velum.',
                  ),
                if (savedCustomAgent && !resetAgent && userAgent == null)
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => setState(() => resetAgent = true),
                    child: const Text('Сбросить User-Agent'),
                  ),
                if (userAgent != null) ...[
                  TextField(
                    key: const ValueKey('arena-import-user-agent'),
                    readOnly: busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    enableIMEPersonalizedLearning: false,
                    onChanged: (value) {
                      userAgent = value;
                      if (error != null) setState(() => error = null);
                    },
                    decoration: const InputDecoration(
                      labelText: 'User-Agent',
                      constraints: BoxConstraints(minHeight: 48),
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'При загрузке подписки провайдер получит этот User-Agent. '
                    'Укажите его только по инструкции провайдера. '
                    'Не вводите пароли или токены.',
                    style: TextStyle(fontSize: 12),
                  ),
                ],
              ],
              if (error != null)
                Padding(
                  key: _failureKey,
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    error!,
                    style: TextStyle(
                      color: colors.isDark
                          ? const Color(0xfffda4af)
                          : colors.error,
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keep the same scrollable and text field when a draft becomes a URL.
/// With a keyboard or large text the footer can scroll with the form.
class _ImportContents extends StatelessWidget {
  const _ImportContents({
    required this.child,
    required this.actions,
    required this.pinActions,
  });
  final Widget child;
  final Widget actions;
  final bool pinActions;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final pin =
          pinActions &&
          box.maxHeight >= 340 &&
          box.maxWidth >= 280 &&
          MediaQuery.textScalerOf(context).scale(14) <= 21;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  child,
                  if (!pin) ...[const SizedBox(height: 18), actions],
                ],
              ),
            ),
          ),
          if (pin)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
              child: actions,
            ),
        ],
      );
    },
  );
}
