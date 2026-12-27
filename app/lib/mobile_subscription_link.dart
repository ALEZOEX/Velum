import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';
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
  bool copying = false;
  String? feedback;

  bool get available => widget.client.subscriptions.any(
    (source) => source.id == widget.sub.id && source.url == widget.sub.url,
  );

  bool get canEdit {
    final client = widget.client;
    return !client.busy &&
        (client.state == 'disconnected' || client.state == 'error') &&
        !client.updatingSubscriptions.contains(widget.sub.id) &&
        client.subscriptions.contains(widget.sub);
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
        if (state != AppLifecycleState.resumed) mask();
      },
    );
  }

  void checkSource() {
    if (!available || (editing && !canEdit)) {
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
    invalidate();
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

  Future<void> copy() async {
    if (copying || !available || ModalRoute.isCurrentOf(context) != true) {
      return;
    }
    setState(() => copying = true);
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
    if (!mounted) return;
    setState(() {
      copying = false;
      feedback = success
          ? 'Ссылка скопирована'
          : 'Не удалось скопировать ссылку';
    });
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    onPopInvokedWithResult: (popped, _) {
      if (popped) request?.cancel();
    },
    child: _dialog(context),
  );

  Widget _dialog(BuildContext context) {
    final visible = available && current;
    return AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      scrollable: true,
      title: const Text('Ссылка подписки'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (saving)
            const Text('Сохраняем подписку…')
          else if (!visible)
            const Text('Ссылка недоступна')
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
                  onPressed: () => setState(() => revealed = !revealed),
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
              'Ссылка даёт доступ к подписке. Не передавайте её другим людям. '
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
              onPressed: () => setState(() => revealed = !revealed),
              child: Text(revealed ? 'Скрыть' : 'Показать'),
            ),
            FilledButton(
              onPressed: copying ? null : copy,
              child: const Text('Копировать ссылку'),
            ),
            TextButton(
              onPressed: canEdit && !copying
                  ? () => setState(() {
                      revealed = false;
                      feedback = null;
                      editing = true;
                    })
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
          onPressed: saving ? null : () => Navigator.pop(context),
          child: Text(editing ? 'Отмена' : 'Закрыть'),
        ),
      ],
    );
  }
}
