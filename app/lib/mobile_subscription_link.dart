import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
import 'mobile_private_screen.dart';
import 'source_app_policy.dart';
import 'subscription_review.dart';

bool hasSubscriptionLink(Subscription sub) {
  final uri = Uri.tryParse(sub.url);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host.isNotEmpty &&
      !uri.authority.contains('@');
}

Future<void> showSubscriptionLink(
  BuildContext context,
  VelumClient client,
  Subscription sub,
) => showDialog<void>(
  context: context,
  builder: (_) => _SubscriptionLink(client, sub),
);

class _SubscriptionLink extends StatefulWidget {
  const _SubscriptionLink(this.client, this.sub);

  final VelumClient client;
  final Subscription sub;

  @override
  State<_SubscriptionLink> createState() => _SubscriptionLinkState();
}

class _SubscriptionLinkState extends State<_SubscriptionLink> {
  late final AppLifecycleListener lifecycle;
  final input = TextEditingController();
  SubscriptionReview? review;
  SubscriptionCheck? request;
  bool editing = false;
  bool saving = false;
  bool revealed = false;
  Object? copyRequest;
  bool expired = false;
  // Invalidate gestures started before the dialog was masked, even if
  // Android resumes before Flutter receives another frame.
  Key consentKey = UniqueKey();
  bool foreground = true;
  String? feedback;

  // A refresh or reimport can reuse the same ID and URL. Only the source
  // revision that opened this dialog may reveal, copy or replace its link.
  bool get available =>
      !expired && widget.client.subscriptions.contains(widget.sub);

  bool get canEdit {
    final client = widget.client;
    return !client.busy &&
        (client.state == 'disconnected' || client.state == 'error') &&
        !client.updatingSubscriptions.contains(widget.sub.id) &&
        available;
  }

  String? get destination {
    final value = input.text.trim();
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.authority.contains('@') ||
        uri.host.contains('%') ||
        value.contains(RegExp(r'[\s\\]')) ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.removeFragment() == Uri.parse(widget.sub.url).removeFragment()) {
      return null;
    }
    return uri.authority;
  }

  @override
  void initState() {
    super.initState();
    widget.client.addListener(checkSource);
    lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        foreground = state == AppLifecycleState.resumed;
        if (!foreground) mask();
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!current) mask();
  }

  void checkSource() {
    if (!available) expired = true;
    if (expired || (editing && !canEdit)) {
      mask();
    } else {
      setState(() {});
    }
  }

  void invalidate() {
    request?.cancel();
    request = null;
    review?.discard();
    review = null;
    feedback = null;
  }

  void mask() => setState(() {
    consentKey = UniqueKey();
    invalidate();
    copyRequest = null;
    editing = false;
    revealed = false;
    input.clear();
  });

  @override
  void dispose() {
    request?.cancel();
    review?.discard();
    input.dispose();
    lifecycle.dispose();
    widget.client.removeListener(checkSource);
    super.dispose();
  }

  bool get current => mounted && ModalRoute.isCurrentOf(context) == true;

  void cancelOrClose() {
    if (!current) return;
    if (editing) {
      mask();
    } else {
      Navigator.pop(context);
    }
  }

  Future<void> check() async {
    if (!current ||
        !editing ||
        !canEdit ||
        destination == null ||
        saving ||
        request != null ||
        review != null) {
      return;
    }
    final token = SubscriptionCheck();
    FocusScope.of(context).unfocus();
    setState(() {
      request = token;
      revealed = false;
      feedback = null;
    });
    SubscriptionReview? result;
    try {
      result = await widget.client.previewSubscriptionReplacement(
        widget.sub,
        input.text.trim(),
        check: token,
      );
    } catch (_) {
      // Neither transport nor parser errors are safe to display.
    }
    if (!current || request != token || !canEdit) {
      result?.discard();
      return;
    }
    setState(() {
      request = null;
      review = result;
      if (result == null) feedback = 'Не удалось проверить ссылку';
    });
  }

  Future<void> replace() async {
    final approved = review;
    if (approved == null || !current || !canEdit || saving) return;
    setState(() {
      saving = true;
      revealed = false;
      review = null;
    });
    try {
      await approved.apply();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        saving = false;
        feedback = 'Не удалось заменить ссылку. Проверьте её ещё раз.';
      });
      return;
    }
    if (mounted && current) Navigator.pop(context);
  }

  bool validPress(Key key) =>
      foreground && key == consentKey && current && available;

  Future<void> copy(Key key) async {
    if (copyRequest != null || !validPress(key)) {
      return;
    }
    final token = Object();
    setState(() => copyRequest = token);
    final url = widget.sub.url;
    var success = false;
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        success =
            await const MethodChannel('velum/private_clipboard')
                .invokeMethod<bool>('copy', url) ==
            true;
      } else {
        await Clipboard.setData(ClipboardData(text: url));
        success = true;
      }
    } catch (_) {
      // Platform errors may include the clipboard payload.
    }
    if (!mounted || token != copyRequest) return;
    setState(() {
      copyRequest = null;
      feedback = success
          ? 'Ссылка скопирована'
          : 'Не удалось скопировать ссылку';
    });
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: saving || !editing,
    onPopInvokedWithResult: (popped, _) {
      if (popped || editing || revealed) mask();
    },
    child: _dialog(context),
  );

  Widget _dialog(BuildContext context) {
    final visible = available && current;
    final key = consentKey;
    void toggle() {
      if (validPress(key)) setState(() => revealed = !revealed);
    }

    final dialog = AlertDialog(
      key: key,
      insetPadding: const EdgeInsets.all(16),
      scrollable: true,
      title: const Text('Ссылка подписки'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (saving)
            const Text('Сохраняем подписку…')
          else if (!visible)
            const Text('Ссылка недоступна. Откройте подписку заново.')
          else if (editing) ...[
            const Text('Проверьте адрес перед отправкой запроса.'),
            TextField(
              controller: input,
              obscureText: !revealed,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autofillHints: null,
              keyboardType: TextInputType.visiblePassword,
              textDirection: TextDirection.ltr,
              onChanged: (_) => setState(invalidate),
              decoration: InputDecoration(
                labelText: 'Новая HTTPS-ссылка',
                errorText: input.text.isNotEmpty && destination == null
                    ? 'Введите другую HTTPS-ссылку без логина и пароля'
                    : null,
                errorMaxLines: 3,
                suffixIcon: IconButton(
                  tooltip: revealed ? 'Скрыть' : 'Показать',
                  onPressed: toggle,
                  icon: Icon(
                    revealed ? Icons.visibility_off : Icons.visibility,
                  ),
                ),
              ),
            ),
            if (destination case final host?)
              Text('Новый адрес — $host', textDirection: TextDirection.ltr),
            if (review case final result?) ...[
              Text(
                'Серверов сейчас — ${result.current}, после замены — ${result.imported}.',
              ),
              const Text(
                'Новая подписка заменит ссылку, список серверов и данные провайдера, включая трафик и срок действия.',
              ),
              if (widget.sub.approvedRouting != null) ...[
                const Text(
                  'Правила прежней подписки не перенесутся. Для новых серверов будет действовать общий профиль.',
                ),
                if (widget.client.androidVpn
                    ? widget.sub.androidApps.custom
                    : widget.sub.sourceApps.mode != SourceAppMode.provider)
                  const Text('Локальный выбор приложений сбросится.'),
              ],
              if (result.removesAuto) const Text(providerAutoRemovalWarning),
              if (result.removalNotice.isNotEmpty)
                Text(result.removalNotice.trim()),
              FilledButton(onPressed: replace, child: const Text('Заменить')),
            ] else
              FilledButton(
                onPressed: destination != null && request == null
                    ? check
                    : null,
                child: Text(request == null ? 'Проверить' : 'Проверяем…'),
              ),
          ] else ...[
            const Text(
              '«Показать» откроет сохранённую ссылку целиком, включая код доступа. '
              'Не передавайте её другим людям. '
              'После копирования другие приложения могут прочитать её из буфера обмена.',
            ),
            const SizedBox(height: 12),
            if (revealed)
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.25,
                ),
                child: SingleChildScrollView(
                  child: Text(
                    widget.sub.url,
                    textDirection: TextDirection.ltr,
                    softWrap: true,
                  ),
                ),
              )
            else
              const Text('Ссылка скрыта'),
            TextButton(
              onPressed: toggle,
              child: Text(revealed ? 'Скрыть' : 'Показать'),
            ),
            FilledButton(
              onPressed: copyRequest == null ? () => copy(key) : null,
              child: const Text('Копировать ссылку'),
            ),
            TextButton(
              onPressed: canEdit && copyRequest == null
                  ? () {
                      if (!validPress(key) || !canEdit) return;
                      setState(() {
                        revealed = false;
                        feedback = null;
                        editing = true;
                      });
                    }
                  : null,
              child: const Text('Изменить ссылку'),
            ),
            if (!canEdit)
              const Text(
                'Для замены отключите VPN и дождитесь завершения обновления.',
              ),
          ],
          if (feedback case final message? when visible)
            Semantics(liveRegion: true, child: Text(message)),
        ],
      ),
      actions: [
        TextButton(
          onPressed: saving ? null : cancelOrClose,
          child: Text(editing ? 'Отмена' : 'Закрыть'),
        ),
      ],
    );
    if (visible && !saving && (editing || revealed)) {
      return mobilePrivateScreen(dialog);
    }
    return dialog;
  }
}
