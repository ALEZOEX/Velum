import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_home_source_header.dart';
import 'mobile_latency.dart';
import 'mobile_probes.dart';
import 'mobile_source_commands.dart';
import 'mobile_profile_info.dart';
import 'mobile_source_labels.dart';

/// One scrollable feed below the VPN control. Rows are built only as they
/// approach the viewport. The selected profile already has its own tile.
class MobileHomeServers extends StatefulWidget {
  const MobileHomeServers({
    super.key,
    required this.client,
    this.connection,
    required this.selectedTile,
    required this.toolbar,
    required this.commands,
    required this.footer,
    required this.onChoose,
    required this.onSource,
    required this.onManage,
  });

  final VelumClient client;
  final Widget? connection;
  final Widget? selectedTile;
  final Widget toolbar;
  final Widget footer;
  final MobileSourceCommands commands;
  final ValueChanged<Profile>? onChoose;
  final ValueChanged<String> onSource;
  final ValueChanged<String> onManage;

  @override
  State<MobileHomeServers> createState() => _MobileHomeServersState();
}

class _Group {
  _Group(this.id);

  final String? id;
  bool hasTcp = false;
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

  List<Subscription> subscriptions = const [];
  Map<String, String> names = const {};
  Map<String, Subscription> sources = const {};

  void _updateSources() {
    // The client replaces immutable subscriptions in place. Status updates
    // can reuse the sanitized titles and their order-dependent ordinals.
    if (listEquals(subscriptions, widget.client.subscriptions)) return;
    subscriptions = List.of(widget.client.subscriptions, growable: false);
    names = mobileSourceLabels(subscriptions);
    sources = {for (final source in subscriptions) source.id: source};
  }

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
      final id = row.subscriptionId;
      final group = bySource.putIfAbsent(id, () => _Group(id));
      group.hasTcp |= row.tcpProbeSupported;
      if (index == selected) continue;
      (row.favorite ? group.favorites : group.others).add(index);
    }
    // A group reduced to just the selected tile loses its toggle. Show
    // newly added servers when the next refresh repopulates it.
    collapsed.removeWhere((id) => (bySource[id]?.size ?? 0) == 0);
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
    _updateSources();
    final colors = Theme.of(context).colorScheme;
    final theme = Theme.of(context).textTheme;
    final surface = colors.surfaceContainerLow.withValues(alpha: .96);
    final current = profiles[selected].subscriptionId;

    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final sideLatency = !largeText && MediaQuery.sizeOf(context).width >= 360;
    final allClosed = rows.length == groups.length - 1;
    Widget header(_Group group) {
      final id = group.id;
      final title = names[id] ?? (id == null ? 'Вручную' : 'Другие серверы');
      final source = sources[id];
      final heading = MobileHomeSourceHeader(
        source: source,
        title: title,
        count: group.size + (id == current ? 1 : 0),
        current: id == current,
        closed: collapsed.contains(id),
        hasTcp: group.hasTcp,
        commands: widget.commands,
        toggle: group.size == 0
            ? null
            : () => setState(() {
                if (!collapsed.remove(id)) collapsed.add(id);
                _indexRows();
              }),
        open: widget.onSource,
        manage: widget.onManage,
      );
      if (source == null ||
          source.autoTransports.isEmpty ||
          collapsed.contains(id)) {
        return heading;
      }
      // Resolve membership only on tap. A status tick must not hash an
      // entire directory and hidden rows must not inflate the picker count.
      final commands = widget.commands;
      final choosing = commands.choosingId == id;
      final choose = commands.chooseAuto;
      final onTap = choosing
          ? commands.cancelAuto
          : choose != null
          ? () => choose(source)
          : null;
      final details = switch (widget.client.running) {
        _ when choosing => [
          if (onTap != null) 'Остановить',
          ?commands.autoProgress,
        ].join(' · '),
        true => 'Для выбора отключите VPN',
        false => 'Разовый выбор в группе Auto провайдера',
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          heading,
          Material(
            color: surface,
            child: ListTile(
              key: ValueKey('home-auto-${source.id}'),
              minTileHeight: 56,
              contentPadding: const EdgeInsets.symmetric(horizontal: 14),
              horizontalTitleGap: 10,
              minLeadingWidth: 20,
              dense: true,
              onTap: onTap,
              enabled: onTap != null,
              leading: Icon(
                choosing ? Icons.stop_circle_outlined : Icons.auto_awesome,
                color: onTap == null ? colors.onSurfaceVariant : colors.primary,
                size: 20,
              ),
              title: Text(
                source.autoTitle.isEmpty ? '$title | Авто' : source.autoTitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                details,
                style: theme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              trailing: onTap != null && !choosing
                  ? const Icon(Icons.chevron_right)
                  : null,
            ),
          ),
        ],
      );
    }

    Widget toolbar() {
      if (profiles.length == 1) return widget.toolbar;
      final label = allClosed ? 'Развернуть все' : 'Свернуть все';
      void toggleAll() => setState(() {
        collapsed.clear();
        if (!allClosed) {
          for (final group in groups) {
            if (group.size > 0) collapsed.add(group.id);
          }
        }
        _indexRows();
      });

      final toggle = TextButton(
        key: const ValueKey('home-toggle-all'),
        style: TextButton.styleFrom(
          minimumSize: const Size.square(48),
          padding: const EdgeInsets.symmetric(horizontal: 6),
          textStyle: theme.labelMedium,
          foregroundColor: colors.onSurfaceVariant,
        ),
        onPressed: toggleAll,
        child: Text(label),
      );
      return LayoutBuilder(
        builder: (_, constraints) {
          if (largeText || constraints.maxWidth < 232) {
            return Column(
              children: [
                widget.toolbar,
                Align(alignment: Alignment.centerRight, child: toggle),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: widget.toolbar),
              Padding(
                padding: const EdgeInsets.only(top: 4, left: 4),
                child: constraints.maxWidth < 310
                    ? IconButton(
                        key: const ValueKey('home-toggle-all'),
                        tooltip: label,
                        style: IconButton.styleFrom(
                          minimumSize: const Size.square(48),
                        ),
                        onPressed: toggleAll,
                        icon: Icon(
                          allClosed ? Icons.unfold_more : Icons.unfold_less,
                        ),
                      )
                    : toggle,
              ),
            ],
          );
        },
      );
    }

    Widget server(_Group group, int offset) {
      final index = group[offset];
      final row = profiles[index];
      final title = mobileProfileTitle(row);
      final ambiguous = duplicates.containsKey(row) || title != row.name;
      final ordinal = '№${index + 1} · $title';
      final last = offset == group.size - 1;
      final latency = sideLatency && row.tcpProbeSupported
          ? null
          : MobileProbes.lastLabel(widget.client, row);
      return Material(
        color: surface,
        borderRadius: last
            ? const BorderRadius.vertical(bottom: Radius.circular(16))
            : null,
        child: ListTile(
          key: ObjectKey(row),
          shape: last
              ? null
              : Border(
                  bottom: BorderSide(
                    color: colors.onSurface.withValues(alpha: .07),
                  ),
                ),
          contentPadding: const EdgeInsets.only(left: 14, right: 6),
          horizontalTitleGap: 10,
          minLeadingWidth: 20,
          minTileHeight: 54,
          dense: true,
          enabled: widget.onChoose != null,
          onTap: () => widget.onChoose?.call(row),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (sideLatency && row.tcpProbeSupported)
                MobileLatency(client: widget.client, profile: row),
              HomeProfileInfoButton(profile: row, number: index + 1),
            ],
          ),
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
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Keep the connection, toolbar and first subscription in
              // one scrollable section. With large fonts the connection
              // alone can be taller than the viewport.
              ?widget.connection,
              toolbar(),
              header(groups.first),
              Material(
                clipBehavior: Clip.antiAlias,
                color: surface,
                borderRadius:
                    collapsed.contains(current) || groups.first.size == 0
                    ? const BorderRadius.vertical(bottom: Radius.circular(16))
                    : null,
                child: Column(
                  children: [
                    if (widget.selectedTile case final tile?)
                      Ink(
                        color: colors.primary.withValues(alpha: .115),
                        child: Semantics(selected: true, child: tile),
                      ),
                    widget.footer,
                  ],
                ),
              ),
            ],
          ),
        ),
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
