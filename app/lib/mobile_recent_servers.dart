import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_favorites.dart';
import 'mobile_profile_info.dart';
import 'mobile_source_labels.dart';

// Keep only local identifiers and a digest. A provider can reuse a row id
// for a different endpoint, and the original URI may contain credentials.
class _Visit {
  _Visit(Profile profile, this.index)
    : id = profile.id,
      source = profile.subscriptionId,
      digest = _digest(profile);

  final String id;
  final String? source;
  final Digest digest;
  int index;

  static final _digests = Expando<Digest>();
  static Digest _digest(Profile profile) {
    // Import keeps a provider row's ID through an unambiguous label change.
    // Compare the entire transport, including SNI and credentials. Old rows
    // without an ID still need the label to distinguish aliases.
    final stable = profile.id.isNotEmpty && profile.subscriptionId != null;
    return _digests[profile] ??= sha256.convert(
      utf8.encode(stable ? profile.uri.split('#').first : profile.uri),
    );
  }

  bool _matches(Profile p) =>
      p.id == id && p.subscriptionId == source && _digest(p) == digest;

  // Status and ping updates are frequent. Only rescan after a reorder or
  // refresh, and resolve again in the picker before accepting a tap.
  bool resolve(List<Profile> profiles) {
    if (index >= 0 && index < profiles.length && _matches(profiles[index])) {
      return true;
    }
    index = profiles.indexWhere(_matches);
    return index >= 0;
  }
}

/// Session history follows confirmed choices across all mobile tabs. Nothing
/// is persisted or attached to the service, and clearing it keeps the choice.
class MobileRecentServers {
  MobileRecentServers(this.client) {
    _sync();
    client.addListener(_sync);
  }

  final VelumClient client;
  final _visits = <_Visit>[];

  void _sync() {
    _visits.retainWhere((visit) => visit.resolve(client.profiles));
    if (client.profileSelectionLocked || client.activeProfileMismatch) return;
    final index = client.selected;
    final current = client.profiles.elementAtOrNull(index);
    if (current == null || _visits.firstOrNull?.index == index) return;
    _visits.removeWhere((visit) => visit.index == index);
    _visits.insert(0, _Visit(current, index));
    if (_visits.length > 6) _visits.removeLast();
  }

  Iterable<Profile> get previous sync* {
    for (final visit in _visits) {
      if (visit.resolve(client.profiles) && visit.index != client.selected) {
        yield client.profiles[visit.index];
      }
    }
  }

  void clear() {
    _visits.clear();
    _sync();
  }

  void dispose() {
    client.removeListener(_sync);
    _visits.clear();
  }

  Future<Profile?> pick(BuildContext context) => showModalBottomSheet<Profile>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: BoxConstraints(
      maxWidth: 480,
      maxHeight: MediaQuery.sizeOf(context).height * .8,
    ),
    builder: (context) => SafeArea(
      child: ListenableBuilder(
        listenable: client,
        builder: (context, _) {
          final names = subscriptionLabels(client.subscriptions);
          final numbers = duplicateProfileNumbers(client.profiles);
          final choices = previous.toList();
          return ListView(
            key: const ValueKey('recent-servers'),
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 12),
            children: [
              ListTile(
                title: Text(
                  'Недавние серверы',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                trailing: IconButton(
                  tooltip: 'Очистить список недавних',
                  icon: const Icon(Icons.clear_all_rounded),
                  onPressed: () {
                    if (ModalRoute.isCurrentOf(context) != true) return;
                    clear();
                    Navigator.pop(context);
                  },
                ),
              ),
              if (choices.isEmpty)
                const ListTile(title: Text('Предыдущие серверы недоступны')),
              for (final profile in choices)
                ListTile(
                  key: ObjectKey(profile),
                  enabled: !client.profileSelectionLocked,
                  title: Text(
                    mobileProfileTitle(profile),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        [
                          if (numbers[profile] case final number?) '№$number',
                          if (profile.subscriptionId == null)
                            'Добавлен вручную'
                          else
                            names[profile.subscriptionId] ?? 'Подписка',
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      QuickServerInfo(client: client, profile: profile),
                    ],
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    if (client.profileSelectionLocked ||
                        ModalRoute.isCurrentOf(context) != true ||
                        !previous.contains(profile)) {
                      return;
                    }
                    Navigator.pop(context, profile);
                  },
                ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Text(
                  'Список очищается при закрытии Velum.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}
