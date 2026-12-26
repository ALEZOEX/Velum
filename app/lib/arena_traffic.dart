import 'dart:math' as math;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_orb.dart';
import 'client.dart';

int? _nonNegative(Object? value) => value is int && value >= 0 ? value : null;

/// Uptime timestamps a status observation, not a new speed measurement.
/// The client polls every three seconds. A missed poll breaks the series.
class _TrafficHistory {
  static const seconds = 60;
  // Allow one second of jitter on the three-second status timer.
  static const _maxInterval = 4;
  static final _histories = Expando<_TrafficHistory>();

  // One observer for the lifetime of the client, including tab switches.
  // ChangeNotifier.dispose releases it. No widget or BuildContext is retained.
  static _TrafficHistory of(VelumClient client) =>
      _histories[client] ??= _TrafficHistory(client);

  _TrafficHistory(this.client) {
    client.addListener(_observe);
    _observe();
  }

  final VelumClient client;
  final down = <int, int>{};
  final up = <int, int>{};
  (int, int)? _session;
  int? _last;

  void _observe() {
    final status = client.status;
    final now = client.running ? _nonNegative(status['uptimeSeconds']) : null;
    final last = _last;
    if (_session != client.diagnosticSession ||
        now == null ||
        last == null ||
        now < last ||
        now - last > _maxInterval) {
      down.clear();
      up.clear();
    }
    _session = client.diagnosticSession;
    _last = now;
    if (now == null) return;

    void record(Map<int, int> series, Object? raw) {
      final rate = _nonNegative(raw);
      if (rate == null) {
        series.clear();
        return;
      }
      series.removeWhere((time, _) => now - time > seconds);
      series[now] = rate;
    }

    record(down, status['downloadRate']);
    record(up, status['uploadRate']);
  }
}

class ArenaTraffic extends StatefulWidget {
  const ArenaTraffic({super.key, required this.client});
  final VelumClient client;

  @override
  State<ArenaTraffic> createState() => _ArenaTrafficState();
}

class _ArenaTrafficState extends State<ArenaTraffic> {
  late _TrafficHistory history;
  bool expanded = false;

  @override
  void initState() {
    super.initState();
    history = _TrafficHistory.of(widget.client);
  }

  @override
  void didUpdateWidget(ArenaTraffic oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.client != widget.client) {
      history = _TrafficHistory.of(widget.client);
      expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final status = widget.client.status;
    final uptime = _nonNegative(status['uptimeSeconds']);
    final down = _nonNegative(status['downloadRate']);
    final up = _nonNegative(status['uploadRate']);
    final tip = expanded
        ? 'Скрыть график скорости'
        : 'Показать график скорости';
    const style = TextStyle(fontSize: 12, fontWeight: FontWeight.w500);

    Widget rate(String glyph, String direction, int value) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          label: direction,
          child: ArenaGlyph(glyph, color: colors.primary, size: 14),
        ),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            '${arenaBytes(value)}/с',
            style: style.copyWith(color: colors.primary),
          ),
        ),
      ],
    );

    return Column(
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          label: tip,
          child: Tooltip(
            message: tip,
            excludeFromSemantics: true,
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => setState(() => expanded = !expanded),
              child: Wrap(
                spacing: 24,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (up != null) rate('ArrowUp', 'Отправка', up),
                  if (uptime != null) Text(arenaDuration(uptime), style: style),
                  if (down != null) rate('ArrowDown', 'Приём', down),
                  if (up == null && down == null && uptime == null)
                    const Text('Нет данных о скорости', style: style),
                ],
              ),
            ),
          ),
        ),
        if (expanded)
          Container(
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(top: 8),
            decoration: BoxDecoration(
              color: colors.surfaceContainerLowest,
              border: Border.all(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('Скорость за последнюю минуту', style: style),
                if (history.down.isEmpty && history.up.isEmpty)
                  Text(
                    'Для графика пока нет данных',
                    style: style.copyWith(color: colors.onSurfaceVariant),
                  )
                else ...[
                  _trend('Приём', history.down, colors.primary),
                  _trend('Отправка', history.up, colors.secondary),
                  const SizedBox(height: 4),
                  DefaultTextStyle(
                    style: style.copyWith(
                      color: colors.onSurfaceVariant,
                      fontSize: 11,
                    ),
                    child: const Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      spacing: 8,
                      children: [Text('−60 с'), Text('Последний статус')],
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _trend(String title, Map<int, int> series, Color color) {
    final peak = series.isEmpty ? null : series.values.reduce(math.max);
    final label = peak == null ? 'нет данных' : 'пик ${arenaBytes(peak)}/с';
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('$title · $label', style: const TextStyle(fontSize: 12)),
          if (peak != null)
            Semantics(
              label: series.length == 1
                  ? '$title, одно наблюдение'
                  : '$title, за ${series.keys.last - series.keys.first} с '
                        'от ${arenaBytes(series.values.first)}/с до ${arenaBytes(series.values.last)}/с',
              child: CustomPaint(
                size: const Size(double.infinity, 40),
                painter: _RatePainter(Map.of(series), peak, color),
              ),
            ),
        ],
      ),
    );
  }
}

class _RatePainter extends CustomPainter {
  const _RatePainter(this.series, this.peak, this.color);
  final Map<int, int> series;
  final int peak;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final plot = (Offset.zero & size).deflate(3);
    final pen = Paint()..color = color.withValues(alpha: .25);
    canvas.drawLine(plot.bottomLeft, plot.bottomRight, pen);
    pen
      ..color = color
      ..strokeWidth = 1.5;
    Offset? prior;
    for (final entry in series.entries) {
      final age = series.keys.last - entry.key;
      final point = Offset(
        plot.right - age / _TrafficHistory.seconds * plot.width,
        plot.bottom - entry.value / math.max(peak, 1) * plot.height,
      );
      if (prior != null) canvas.drawLine(prior, point, pen);
      canvas.drawCircle(point, 2, pen);
      prior = point;
    }
  }

  @override
  bool shouldRepaint(_RatePainter oldDelegate) =>
      oldDelegate.color != color || !mapEquals(oldDelegate.series, series);
}
