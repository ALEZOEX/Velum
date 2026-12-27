import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'client.dart';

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
  bool revealed = false;
  bool copying = false;
  String? feedback;

  bool get available => widget.client.subscriptions.any(
    (source) => source.id == widget.sub.id && source.url == widget.sub.url,
  );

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
    if (!available) mask();
  }

  void mask() => setState(() {
    revealed = false;
    feedback = null;
  });

  @override
  void dispose() {
    lifecycle.dispose();
    widget.client.removeListener(checkSource);
    super.dispose();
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
  Widget build(BuildContext context) {
    final current = available && ModalRoute.isCurrentOf(context) == true;
    return AlertDialog(
      insetPadding: const EdgeInsets.all(16),
      scrollable: true,
      title: const Text('Ссылка подписки'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!current)
            const Text('Ссылка недоступна')
          else ...[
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
            if (feedback case final message?)
              Semantics(liveRegion: true, child: Text(message)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Закрыть'),
        ),
      ],
    );
  }
}
