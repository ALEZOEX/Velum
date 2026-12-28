import 'package:flutter/material.dart';

import 'client.dart';
import 'mobile_source_commands.dart';

/// Group actions refer to the displayed source, never to its position in the
/// list. The header stays usable when a long title or text scaling wraps.
class MobileHomeSourceHeader extends StatelessWidget {
  const MobileHomeSourceHeader({
    super.key,
    required this.source,
    required this.title,
    required this.count,
    required this.current,
    required this.closed,
    required this.hasTcp,
    required this.commands,
    required this.toggle,
    required this.open,
    required this.manage,
  });

  final Subscription? source;
  final String title;
  final int count;
  final bool current, closed, hasTcp;
  final MobileSourceCommands commands;
  final VoidCallback? toggle;
  final ValueChanged<String> open;
  final ValueChanged<String> manage;

  Widget _action({
    required String label,
    required IconData icon,
    required VoidCallback? onTap,
    String? hint,
    Key? key,
    bool waiting = false,
  }) => Semantics(
    button: true,
    enabled: onTap != null,
    label: label,
    onTap: onTap,
    excludeSemantics: true,
    child: Tooltip(
      message: hint ?? label,
      child: IconButton(
        key: key,
        style: IconButton.styleFrom(minimumSize: const Size.square(48)),
        onPressed: onTap,
        icon: waiting
            ? const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(icon, size: 23),
      ),
    ),
  );

  String? _schedule(Subscription? sub) {
    if (sub == null) return null;
    final minutes = sub.intervalMinutes;
    final interval = minutes % 60 == 0 ? '${minutes ~/ 60} ч' : '$minutes мин';
    final last = sub.lastUpdated?.toLocal();
    String pad(int n) => n.toString().padLeft(2, '0');
    final parts = [
      if (last != null)
        '${pad(last.day)}.${pad(last.month)} · ${pad(last.hour)}:${pad(last.minute)}',
      if (sub.autoUpdate) 'Авто · $interval',
    ];
    return parts.isEmpty ? null : parts.join('   ');
  }

  @override
  Widget build(BuildContext context) {
    final s = source;
    final colors = Theme.of(context).colorScheme;
    final theme = Theme.of(context).textTheme;
    final header = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          semanticsLabel: s == null ? null : 'Подписка · $title',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        Text(
          current && s != null
              ? 'Серверов в подписке · $count'
              : 'Серверов · $count',
          style: theme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
        ),
        if (_schedule(s) case final schedule?)
          Text(
            schedule,
            style: theme.labelSmall?.copyWith(color: colors.onSurfaceVariant),
          ),
      ],
    );
    final caption = Row(
      children: [
        if (toggle != null)
          _action(
            label: '${closed ? 'Развернуть' : 'Свернуть'} · $title',
            onTap: toggle,
            icon: closed ? Icons.expand_more : Icons.expand_less,
          )
        else
          const SizedBox(width: 14),
        Expanded(
          child: s == null
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: header,
                )
              : TextButton(
                  style: TextButton.styleFrom(
                    alignment: Alignment.centerLeft,
                    minimumSize: const Size(48, 52),
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    shape: const RoundedRectangleBorder(),
                  ),
                  onPressed: () => open(s.id),
                  child: header,
                ),
        ),
      ],
    );
    final pinging = s != null && commands.pingingId == s.id;
    final bar = s == null
        ? null
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _action(
                key: ValueKey('home-refresh-${s.id}'),
                label: current ? 'Обновить' : 'Обновить подписку · $title',
                hint: 'Обновить подписку · $title',
                icon: Icons.refresh_rounded,
                waiting: commands.refreshingId == s.id,
                onTap: commands.refresh == null
                    ? null
                    : () => commands.refresh!(s),
              ),
              _action(
                key: ValueKey('home-ping-${s.id}'),
                label: pinging
                    ? 'Остановить замер · $title'
                    : 'Проверить пинг · $title',
                hint: pinging
                    ? 'Остановить замер · $title'
                    : !hasTcp
                    ? 'В этой подписке нет серверов для замера TCP'
                    : commands.ping == null
                    ? 'Пинг всей подписки доступен при выключенном VPN и без других замеров'
                    : 'Проверить пинг · $title',
                icon: pinging
                    ? Icons.stop_circle_outlined
                    : Icons.speed_rounded,
                onTap: pinging
                    ? commands.cancelPing
                    : !hasTcp || commands.ping == null
                    ? null
                    : () => commands.ping!(s),
              ),
              _action(
                key: ValueKey('home-manage-${s.id}'),
                label: 'Управление подпиской · $title',
                icon: Icons.more_horiz_rounded,
                onTap: () => manage(s.id),
              ),
            ],
          );
    final feedback = s != null && commands.feedbackId == s.id
        ? commands.feedback
        : null;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: Color.alphaBlend(
          colors.primary.withValues(alpha: .07),
          colors.surfaceContainerLow.withValues(alpha: .96),
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: const Radius.circular(18),
            bottom: Radius.circular(!current && closed ? 18 : 0),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, box) {
                if (bar == null) return caption;
                final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
                // Allow a short wrapped caption between the 48 dp toggle
                // and three actions even on a 320 dp phone.
                if (box.maxWidth < 144 + 48 + 104 * scale) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      caption,
                      Align(alignment: Alignment.centerRight, child: bar),
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: caption),
                    bar,
                  ],
                );
              },
            ),
            if (feedback != null)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                  child: Text(feedback, style: theme.bodySmall),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
