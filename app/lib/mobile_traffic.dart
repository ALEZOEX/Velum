import 'package:flutter/material.dart';

import 'arena_orb.dart';

/// Android measures rates between worker samples. Multiple UI polls may see
/// the same reading, so the time between redraws is not a sampling interval.
class MobileTraffic extends StatefulWidget {
  const MobileTraffic({
    super.key,
    this.diagnostics = false,
    required this.appOnly,
    required this.bytes,
    required this.uptime,
    required this.downloadRate,
    required this.uploadRate,
  });

  final bool diagnostics;
  final bool appOnly;
  final int bytes;
  final int? uptime;
  final Object? downloadRate;
  final Object? uploadRate;

  @override
  State<MobileTraffic> createState() => _MobileTrafficState();
}

typedef _Point = ({int time, int down, int up});

class _MobileTrafficState extends State<MobileTraffic>
    with WidgetsBindingObserver {
  final history = <_Point>[];

  int minutes = 1;
  bool expanded = false;
  Widget? trend;

  void reset() {
    history.clear();
    minutes = 1;
    trend = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    record();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Background polls can still arrive after pausing. Wait for a new poll
    // before showing rates when Android brings the app back.
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      setState(reset);
    }
  }

  @override
  void didUpdateWidget(MobileTraffic oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.bytes < oldWidget.bytes ||
        widget.appOnly != oldWidget.appOnly ||
        widget.diagnostics != oldWidget.diagnostics) {
      reset();
    }
    record();
  }

  // Parents key this widget by live route session and counter source.
  // Uptime dates the observation. Android can return a cached measurement.
  void record() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      reset();
      return;
    }
    final now = widget.uptime;
    final rates = current;
    if (now == null || now < 0 || rates == null) {
      reset();
      return;
    }
    final point = (time: now, down: rates.$1, up: rates.$2);
    if (history.isNotEmpty) {
      final elapsed = now - history.last.time;
      // The client polls every three seconds, allowing one second of jitter.
      if (elapsed < 0 || elapsed > 4) reset();
      if (elapsed == 0) {
        if (history.last == point) return;
        history.removeLast();
      }
    }
    trend = null;
    // At most one observation per second, including both endpoints.
    final limit = widget.diagnostics ? 900 : 60;
    history.removeWhere((point) => now - point.time > limit);
    history.add(point);
  }

  (int, int)? get current => switch ((widget.downloadRate, widget.uploadRate)) {
    (final int down, final int up) when down >= 0 && up >= 0 => (down, up),
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rates = history.lastOrNull;
    final appOnly = widget.appOnly;
    final bytes = widget.bytes;
    return Column(
      children: [
        ExpansionTile(
          onExpansionChanged: (value) => setState(() => expanded = value),
          tilePadding: EdgeInsets.zero,
          minTileHeight: 48,
          title: Text(
            appOnly
                ? 'Трафик Velum (UID) за сеанс · ${arenaBytes(bytes)}'
                : 'Трафик VPN-интерфейса за сеанс · ${arenaBytes(bytes)}',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium,
          ),
          subtitle: rates == null
              ? null
              : Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 16,
                  children: [
                    for (final (label, rate) in [
                      ('Приём', rates.down),
                      ('Отдача', rates.up),
                    ])
                      Text(
                        '$label ${arenaBytes(rate)}/с',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.primary,
                        ),
                      ),
                  ],
                ),
          childrenPadding: const EdgeInsets.only(bottom: 8),
          children: [
            Text(
              'Принято и отправлено в сумме · $bytes Б',
              textAlign: TextAlign.center,
            ),
            if (expanded && history.length >= 2)
              trend ??= _Trend(
                points: history
                    .where((p) => history.last.time - p.time <= minutes * 60)
                    .toList(),
                minutes: minutes,
                available: widget.diagnostics
                    ? history.last.time - history.first.time
                    : 0,
                onSelected: (value) => setState(() {
                  minutes = value;
                  trend = null;
                }),
                diagnostics: widget.diagnostics,
              ),
            if (rates != null)
              Text(
                widget.diagnostics
                    ? 'Вверху — скорость между двумя последними замерами Android.'
                    : 'Средняя скорость между двумя последними замерами.',
                style: theme.textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
          ],
        ),
        if (appOnly)
          Text(
            'Весь трафик приложения, включая служебные запросы.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall,
          ),
      ],
    );
  }
}

class _Trend extends StatelessWidget {
  const _Trend({
    required this.points,
    required this.minutes,
    required this.available,
    required this.onSelected,
    required this.diagnostics,
  });

  final bool diagnostics;
  final int minutes;
  final int available;
  final ValueChanged<int> onSelected;

  // Android exposes cached rates, not directional byte deltas. Estimate
  // each interval with its ending reading; the first has no known start.
  int average(List<int> values, int peak) {
    var total = 0.0;
    for (var i = 1; i < points.length; i++) {
      total += values[i].toDouble() * (points[i].time - points[i - 1].time);
    }
    return (total / (points.last.time - points.first.time)).round().clamp(
      0,
      peak,
    );
  }

  final List<_Point> points;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final span = points.last.time - points.first.time;

    Widget series(String label, List<int> values, Color color) {
      final peak = values.reduce((a, b) => a > b ? a : b);
      final change = values.last.compareTo(values.first);
      final trend = switch (change) {
        1 => 'выше',
        -1 => 'ниже',
        _ => 'такой же',
      };
      final title = '$label · пик ${arenaBytes(peak)}/с';
      final mean = diagnostics
          ? 'Средняя ≈ ${arenaBytes(average(values, peak))}/с'
          : '';
      return Semantics(
        container: true,
        excludeSemantics: true,
        label:
            '$title. ${diagnostics ? '$mean. ' : ''}За $span с скорость стала $trend. '
            'В начале ${arenaBytes(values.first)}/с, сейчас ${arenaBytes(values.last)}/с.',
        child: Column(
          children: [
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelLarge,
            ),
            if (diagnostics) Text(mean, textAlign: TextAlign.center),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: CustomPaint(
                painter: _Dots(
                  points,
                  values,
                  peak,
                  color,
                  theme.colorScheme.outlineVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          if (available > 60)
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              children: [
                for (final value in [1, 5, 15])
                  if (value != 15 || available > 300)
                    ChoiceChip(
                      label: Text('$value мин'),
                      selected: value == minutes,
                      onSelected: (_) => onSelected(value),
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                    ),
              ],
            ),
          Text(
            'Замеры за последние $span с',
            style: theme.textTheme.titleSmall,
            textAlign: TextAlign.center,
          ),
          if (diagnostics)
            Text(
              'Средняя учитывает длительность интервалов между опросами по показанию в конце каждого интервала. Android может повторять показания.',
              style: theme.textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          series('Приём', [
            for (final p in points) p.down,
          ], theme.colorScheme.primary),
          series('Отдача', [
            for (final p in points) p.up,
          ], theme.colorScheme.tertiary),
        ],
      ),
    );
  }
}

class _Dots extends CustomPainter {
  const _Dots(this.points, this.values, this.peak, this.color, this.grid);

  final List<_Point> points;
  final List<int> values;
  final int peak;
  final Color color;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    const inset = 4.0;
    final bottom = size.height - inset;
    final right = size.width - inset;
    final paint = Paint()..color = grid;
    canvas.drawLine(Offset(inset, bottom), Offset(right, bottom), paint);
    paint.color = color;
    final start = points.first.time;
    final span = points.last.time - start;
    // Discrete observations only. Do not interpolate between cached readings.
    for (var i = 0; i < points.length; i++) {
      final x = inset + (right - inset) * ((points[i].time - start) / span);
      final y = bottom - (bottom - inset) * (peak == 0 ? 0 : values[i] / peak);
      canvas.drawCircle(Offset(x, y), 2.5, paint);
    }
  }

  @override
  bool shouldRepaint(_Dots oldDelegate) =>
      oldDelegate.points != points ||
      oldDelegate.color != color ||
      oldDelegate.grid != grid;
}
