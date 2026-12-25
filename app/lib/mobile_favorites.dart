import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_profile_info.dart';

Future<Profile?> showFavoriteServers(BuildContext context, VelumClient client) {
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
      child: ListenableBuilder(
        listenable: client,
        builder: (context, _) {
          final current =
              client.profiles.isEmpty || client.activeProfileMismatch
              ? null
              : client.profiles[client.selected];
          final profiles = [
            ?current,
            for (final profile in client.profiles)
              if (profile.favorite && profile != current) profile,
          ];
          return ListView.builder(
            key: const ValueKey('favorite-servers'),
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 12),
            itemCount: profiles.length,
            itemBuilder: (context, index) {
              final profile = profiles[index];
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
                  profile.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: MobileProfileInfo(profile: profile),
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
  );
}
