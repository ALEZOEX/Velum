import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'arena_icons.dart';
import 'arena_style.dart';

class ArenaOrb extends StatelessWidget {
  const ArenaOrb({
    super.key,
    required this.running,
    required this.verified,
    required this.busy,
    required this.onPressed,
  });

  final bool running;
  final bool verified;
  final bool busy;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final acid = colors.primary;
    return SizedBox(
      width: 192,
      height: 192,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: const Size.square(192),
            painter: _OrbRings(
              running ? acid : Theme.of(context).colorScheme.secondary,
              running,
            ),
          ),
          Container(
            width: 144,
            height: 144,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                center: const Alignment(-.3, -.45),
                colors: [
                  running
                      ? acid.withValues(alpha: .22)
                      : const Color(0xffa855f7).withValues(alpha: .20),
                  Theme.of(context).colorScheme.surfaceContainerLowest,
                ],
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(
                    alpha: colors.isDark ? .52 : .16,
                  ),
                  offset: const Offset(0, 14),
                  blurRadius: 34,
                ),
              ],
              border: Border.all(
                color: running
                    ? acid
                    : const Color(0xffa855f7).withValues(alpha: .32),
                width: 1.5,
              ),
            ),
            child: Material(
              color: Colors.transparent,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('arena-power'),
                customBorder: const CircleBorder(),
                onTap: busy ? null : onPressed,
                child: Center(
                  child: busy
                      ? SizedBox(
                          width: 42,
                          height: 42,
                          child: CircularProgressIndicator(
                            color: acid,
                            strokeWidth: 3,
                          ),
                        )
                      : ArenaGlyph(
                          running && verified ? 'Shield' : 'Power',
                          size: running ? 64 : 60,
                          color: running
                              ? acid
                              : colors.isDark
                              ? const Color(0xffcfc3ea)
                              : colors.secondary,
                        ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String arenaBytes(int? value) {
  if (value == null) return '—';
  if (value < 1024) return '$value Б';
  if (value < 1024 * 1024) return '${(value / 1024).toStringAsFixed(0)} КБ';
  if (value < 1024 * 1024 * 1024) {
    return '${(value / 1024 / 1024).toStringAsFixed(1)} МБ';
  }
  return '${(value / 1024 / 1024 / 1024).toStringAsFixed(1)} ГБ';
}

String arenaDuration(int value) =>
    '${(value ~/ 3600).toString().padLeft(2, '0')}:${(value ~/ 60 % 60).toString().padLeft(2, '0')}:${(value % 60).toString().padLeft(2, '0')}';
String arenaDate(DateTime value) =>
    '${value.day.toString().padLeft(2, '0')}.${value.month.toString().padLeft(2, '0')} ${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

class _OrbRings extends CustomPainter {
  const _OrbRings(this.accent, this.running);
  final Color accent;
  final bool running;
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..color = accent.withValues(alpha: running ? .9 : .30);
    canvas.drawCircle(center, size.width * .46, paint);
    paint
      ..strokeWidth = 1.4
      ..color = accent.withValues(alpha: running ? .45 : .18);
    final rect = Rect.fromCircle(center: center, radius: size.width * .415);
    for (var angle = 0.0; angle < 2 * math.pi; angle += .64) {
      canvas.drawArc(rect, angle, .36, false, paint);
    }
  }

  @override
  bool shouldRepaint(_OrbRings oldDelegate) =>
      oldDelegate.accent != accent || oldDelegate.running != running;
}
