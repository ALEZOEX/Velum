import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_profile_info.dart';
import 'vless_copy.dart';

export 'vless_copy.dart' show VlessCopy;

Future<void> showMobileServerCopy(
  BuildContext context,
  VelumClient client,
  Profile source,
) async {
  final draft = VlessCopy.fromSubscription(source);
  if (draft == null) return;
  var address = draft.address;
  var port = draft.port.toString();
  var sni = draft.sni;
  String? error;

  final copy = await showDialog<Profile>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        void confirm() {
          if (ModalRoute.isCurrentOf(context) != true) return;
          try {
            final profile = draft.build(address: address, port: port, sni: sni);
            final identity = profileIdentity(profile.uri);
            if (client.profiles.any(
              (p) =>
                  p.subscriptionId == null &&
                  profileIdentity(p.uri) == identity,
            )) {
              update(() => error = 'Такой сервер уже есть в личных профилях.');
              return;
            }
            Navigator.pop(context, profile);
          } on FormatException catch (e) {
            update(() => error = e.message);
          }
        }

        return AlertDialog(
          insetPadding: const EdgeInsets.all(16),
          scrollable: true,
          title: const Text('Личная копия'),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                mobileTransport(source),
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: 8),
              const Text(
                'Копия сохранится отдельно и не будет обновляться вместе с подпиской. Текущее подключение не изменится.',
              ),
              const SizedBox(height: 16),
              TextFormField(
                initialValue: address,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Адрес сервера'),
                onChanged: (value) => address = value,
              ),
              const SizedBox(height: 12),
              TextFormField(
                initialValue: port,
                keyboardType: TextInputType.number,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Порт'),
                onChanged: (value) => port = value,
              ),
              const SizedBox(height: 12),
              TextFormField(
                initialValue: sni,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'SNI'),
                onChanged: (value) => sni = value,
              ),
              if (error != null) ...[
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Отмена'),
            ),
            FilledButton(
              onPressed: confirm,
              child: const Text('Сохранить копию'),
            ),
          ],
        );
      },
    ),
  );
  if (copy == null || !context.mounted) return;
  final index = client.indexOf(source);
  String message;
  if (index < 0 || client.profiles[index].uri != source.uri) {
    message = 'Сервер изменился. Выберите его заново.';
  } else {
    try {
      await client.importText(copy.uri);
      message = 'Личная копия сохранена.';
    } catch (_) {
      message = 'Не удалось сохранить копию сервера.';
    }
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}
