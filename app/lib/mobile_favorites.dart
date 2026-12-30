import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_probes.dart';
import 'mobile_profile_info.dart';
import 'mobile_source_labels.dart';

Future<Profile?> showFavoriteServers(BuildContext context, VelumClient client) {
  var byLatency = false;
  return showModalBottomSheet<Profile>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    constraints: BoxConstraints(
      maxWidth: 480,
      maxHeight: MediaQuery.sizeOf(context).height * .75,
    ),
    builder: (context) => SafeArea(
      child: StatefulBuilder(
        builder: (context, setState) => ListenableBuilder(
          listenable: client,
          builder: (context, _) {
            final numbers = duplicateProfileNumbers(client.profiles);
            final names = subscriptionLabels(client.subscriptions);
            final current =
                client.profiles.isEmpty || client.activeProfileMismatch
                ? null
                : client.profiles[client.selected];
            final profiles = [
              for (final profile in client.profiles)
                if (profile.favorite && profile != current) profile,
            ];
            final canSort =
                profiles.length > 1 &&
                MobileProbes.hasMeasurement(client, profiles);
            if (canSort && byLatency) {
              MobileProbes.sortByHistory(client, profiles);
            }
            if (current != null) profiles.insert(0, current);
            return ListView.builder(
              key: const ValueKey('favorite-servers'),
              shrinkWrap: true,
              padding: const EdgeInsets.only(bottom: 12),
              itemCount: profiles.length + (canSort ? 1 : 0),
              itemBuilder: (context, index) {
                if (canSort && index == 0) {
                  return Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: FilterChip(
                        label: const Text('По задержке TCP'),
                        selected: byLatency,
                        onSelected: (value) =>
                            setState(() => byLatency = value),
                      ),
                    ),
                  );
                }
                final profile = profiles[canSort ? index - 1 : index];
                final selected = profile == current;

                void choose() {
                  if (client.profileSelectionLocked ||
                      ModalRoute.isCurrentOf(context) != true) {
                    return;
                  }
                  Navigator.pop(context, profile);
                }

                return ListTile(
                  key: ObjectKey(profile),
                  enabled: !client.profileSelectionLocked,
                  selected: selected,
                  onTap: choose,
                  leading: selected
                      ? const Icon(
                          Icons.check_circle,
                          semanticLabel: 'Текущий сервер',
                        )
                      : const Icon(Icons.star),
                  title: Text(
                    mobileProfileTitle(profile),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (numbers[profile] case final number?)
                        Text(
                          [
                            '№$number',
                            ?names[profile.subscriptionId],
                          ].join(' · '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      QuickServerInfo(client: client, profile: profile),
                    ],
                  ),
                  trailing: IconButton(
                    tooltip: 'Параметры сервера',
                    style: IconButton.styleFrom(
                      minimumSize: const Size.square(48),
                    ),
                    icon: const Icon(Icons.info_outline),
                    onPressed: () async {
                      final pick = await showProfileInfo(
                        context,
                        profile,
                        picker: selected ? null : client,
                      );
                      if (context.mounted && pick == true) choose();
                    },
                  ),
                );
              },
            );
          },
        ),
      ),
    ),
  );
}

class QuickServerInfo extends StatelessWidget {
  const QuickServerInfo({
    super.key,
    required this.client,
    required this.profile,
  });

  final VelumClient client;
  final Profile profile;

  @override
  Widget build(BuildContext context) {
    final info = MobileProfileInfo(profile: profile);
    final label = MobileProbes.lastLabel(client, profile);
    if (label == null) return info;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        info,
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}
