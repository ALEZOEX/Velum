import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_source_labels.dart';

bool canDeleteDesktopSource(VelumClient client, Subscription source) =>
    client.subscriptions.contains(source) &&
    !client.profileSelectionLocked &&
    !client.updatingSubscriptions.contains(source.id) &&
    !client.isActiveSubscription(source.id) &&
    (source.approvedRouting == null || client.canChangeSourcePolicy);

/// Home and the subscription library use the same local-only deletion flow.
Future<void> deleteDesktopSource(
  BuildContext context,
  VelumClient client,
  Subscription source,
) async {
  void feedback(String message) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  const changed = 'Подписка изменилась. Проверьте выбор перед удалением.';
  if (!canDeleteDesktopSource(client, source)) {
    feedback(changed);
    return;
  }
  final id = source.id;
  String? label() => mobileSourceLabels(client.subscriptions)[id];
  int count() => client.profiles.where((p) => p.subscriptionId == id).length;
  final name = label();
  final size = count();
  final notice = client.autoConnectRemovalNotice(id);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text('Удалить подписку «$name»?'),
      content: Text(
        'Серверов к удалению · $size\n\n'
        'С этого устройства удалятся подписка, её серверы и правила. '
        'Другие подписки сохранятся. Доступ у провайдера не отменится.$notice',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Отмена'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Продолжить'),
        ),
      ],
    ),
  );
  if (!context.mounted || confirmed != true) return;
  if (!canDeleteDesktopSource(client, source) ||
      name != label() ||
      size != count() ||
      notice != client.autoConnectRemovalNotice(id)) {
    feedback(changed);
    return;
  }
  try {
    await client.removeSubscription(id);
    feedback('Подписка и её серверы удалены с этого устройства.');
  } on FormatException catch (error) {
    feedback(error.message);
  } catch (_) {
    feedback('Не удалось удалить подписку. Проверьте доступ к файлам.');
  }
}
