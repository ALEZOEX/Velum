import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_probes.dart';
import 'mobile_profile_info.dart';
import 'mobile_source_labels.dart';

/// One scrollable feed below the VPN control. Rows are built only as they
/// approach the viewport. The selected profile already has its own tile.
class MobileHomeServers extends StatefulWidget {
  const MobileHomeServers({
    super.key,
    required this.client,
    required this.onChoose,
    required this.onSource,
    required this.onManage,
  });

  final VelumClient client;
  final ValueChanged<Profile>? onChoose;
  final ValueChanged<String> onSource;
  final ValueChanged<String> onManage;

  @override
  State<MobileHomeServers> createState() => _MobileHomeServersState();
}

class _Group {
  _Group(this.id);

  final String? id;
  final favorites = <int>[];
  final others = <int>[];
  int get size => favorites.length + others.length;

  int operator [](int index) => index < favorites.length
      ? favorites[index]
      : others[index - favorites.length];
}

class _MobileHomeServersState extends State<MobileHomeServers> {
  final collapsed = <String?>{};
  List<Profile> profiles = const [];
  int selected = -1;
  List<_Group> groups = const [];
  final rows = <(_Group, int)>[];
  Map<Profile, int> duplicates = const {};

  void _updateGroups() {
    final client = widget.client;
    // Profile is immutable. A status sample does not change order, stars
    // or sources. A refresh can replace rows without changing the count.
    if (selected == client.selected && listEquals(profiles, client.profiles)) {
      return;
    }
    profiles = List.of(client.profiles, growable: false);
    selected = client.selected;
    duplicates = duplicateProfileNumbers(profiles);
    final current = profiles[selected].subscriptionId;
    final bySource = {current: _Group(current)};
    for (final (index, row) in profiles.indexed) {
      if (index == selected) continue;
      final id = row.subscriptionId;
      final group = bySource.putIfAbsent(id, () => _Group(id));
      (row.favorite ? group.favorites : group.others).add(index);
    }
    collapsed.removeWhere((id) => !bySource.containsKey(id));
    if (groups.isEmpty || groups.first.id != current) collapsed.remove(current);
    groups = bySource.values.toList(growable: false);
    _indexRows();
  }

  void _indexRows() {
    // One lazy delegate even for a directory with hundreds of sources.
    // The current header stays addressable with large accessibility fonts.
    rows.clear();
    for (final group in groups) {
      if (group != groups.first) rows.add((group, -1));
      if (!collapsed.contains(group.id)) {
        for (var i = 0; i < group.size; i++) {
          rows.add((group, i));
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    _updateGroups();
    final names = mobileSourceLabels(widget.client.subscriptions);
    final colors = Theme.of(context).colorScheme;
    final theme = Theme.of(context).textTheme;
    final surface = colors.surfaceContainerLow.withValues(alpha: .96);
    final current = profiles[selected].subscriptionId;

    Widget header(_Group group) {
      final id = group.id;
      final count = group.size + (id == current ? 1 : 0);
      final source = names[id];
      final title = source ?? (id == null ? 'Вручную' : 'Другие серверы');
      final closed = collapsed.contains(id);
      final label = id == current && source != null
          ? 'Серверов в подписке · $count'
          : 'Серверов · $count';
      final caption = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          Text(
            label,
            style: theme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
          ),
        ],
      );
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Material(
          color: Color.alphaBlend(
            colors.primary.withValues(alpha: .07),
            surface,
          ),
          borderRadius: BorderRadius.vertical(
            top: const Radius.circular(16),
            bottom: Radius.circular(closed || group.size == 0 ? 16 : 0),
          ),
          child: Row(
            children: [
              if (group.size > 0)
                IconButton(
                  style: IconButton.styleFrom(
                    minimumSize: const Size.square(48),
                  ),
                  tooltip: '${closed ? 'Развернуть' : 'Свернуть'} · $title',
                  onPressed: () => setState(() {
                    if (!collapsed.remove(id)) collapsed.add(id);
                    _indexRows();
                  }),
                  icon: Icon(closed ? Icons.expand_more : Icons.expand_less),
                )
              else
                const SizedBox(width: 16),
              Expanded(
                child: id != null && source != null
                    ? TextButton(
                        style: TextButton.styleFrom(
                          alignment: Alignment.centerLeft,
                          minimumSize: const Size(48, 52),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          shape: const RoundedRectangleBorder(),
                        ),
                        onPressed: () => widget.onSource(id),
                        child: caption,
                      )
                    : Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: caption,
                      ),
              ),
              if (id != null && source != null)
                Tooltip(
                  message: 'Управление подпиской · $title',
                  child:
                      MediaQuery.textScalerOf(context).scale(14) > 19 ||
                          MediaQuery.sizeOf(context).width < 314
                      ? IconButton(
                          style: IconButton.styleFrom(
                            minimumSize: const Size.square(48),
                          ),
                          onPressed: () => widget.onManage(id),
                          icon: const Icon(Icons.tune_rounded),
                        )
                      : TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size.square(48),
                            textStyle: theme.labelMedium,
                          ),
                          onPressed: () => widget.onManage(id),
                          child: const Text('Управлять'),
                        ),
                ),
            ],
          ),
        ),
      );
    }

    Widget server(_Group group, int offset) {
      final index = group[offset];
      final row = profiles[index];
      final title = mobileProfileTitle(row);
      final ambiguous = duplicates.containsKey(row) || title != row.name;
      final ordinal = '№${index + 1} · $title';
      final last = offset == group.size - 1;
      final latency = MobileProbes.lastLabel(widget.client, row);
      return Material(
        color: surface,
        borderRadius: last
            ? const BorderRadius.vertical(bottom: Radius.circular(16))
            : null,
        child: ListTile(
          key: ObjectKey(row),
          contentPadding: const EdgeInsets.only(left: 14, right: 6),
          horizontalTitleGap: 10,
          minLeadingWidth: 20,
          minTileHeight: 54,
          dense: true,
          enabled: widget.onChoose != null,
          onTap: () => widget.onChoose?.call(row),
          trailing: HomeProfileInfoButton(profile: row, number: index + 1),
          leading: Icon(
            row.favorite ? Icons.star_rounded : Icons.dns_outlined,
            size: 20,
            color: row.favorite && widget.onChoose != null
                ? colors.primary
                : colors.onSurfaceVariant,
            semanticLabel: row.favorite ? 'В избранном' : null,
          ),
          title: Text(
            ambiguous ? ordinal : title,
            semanticsLabel: ordinal,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
          ),
          subtitle: ambiguous
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MobileProfileInfo(profile: row),
                    if (latency != null) Text(latency),
                  ],
                )
              : Text(
                  [mobileTransport(row), ?latency].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
        ),
      );
    }

    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: header(groups.first)),
        SliverList.builder(
          itemCount: rows.length,
          itemBuilder: (_, index) {
            final (group, offset) = rows[index];
            return offset < 0 ? header(group) : server(group, offset);
          },
        ),
      ],
    );
  }
}
