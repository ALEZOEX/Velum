import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'arena_style.dart';

class ArenaGlyph extends StatelessWidget {
  const ArenaGlyph(this.name, {super.key, this.size = 16, this.color});
  final String name;
  final double size;
  final Color? color;
  @override
  Widget build(BuildContext context) => Center(
    widthFactor: 1,
    heightFactor: 1,
    child: SizedBox(
      width: size,
      height: size,
      child: SvgPicture.asset(
        'assets/icons/$name.svg',
        width: size,
        height: size,
        colorFilter: ColorFilter.mode(
          color ?? IconTheme.of(context).color ?? Colors.white,
          BlendMode.srcIn,
        ),
      ),
    ),
  );
}

Color _smallInk(ColorScheme color, bool acid) => acid
    ? color.primary
    : color.isDark
    ? const Color(0xffd8ccf0)
    : color.onSurfaceVariant;

ButtonStyle arenaSmallButtonStyle(ColorScheme color, {bool acid = false}) {
  return IconButton.styleFrom(
    backgroundColor: acid
        ? color.primary.withValues(alpha: .14)
        : color.isDark
        ? const Color(0xa61a0e31)
        : color.surfaceContainerLowest,
    foregroundColor: _smallInk(color, acid),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(
        color: acid
            ? color.primary.withValues(alpha: .45)
            : const Color(0x38a855f7),
      ),
    ),
  );
}

Widget arenaSmallButton(
  String glyph,
  String tooltip,
  VoidCallback? onTap, {
  bool acid = false,
  double size = 36,
}) => SizedBox(
  width: size,
  height: size,
  child: Builder(
    builder: (context) {
      final color = Theme.of(context).colorScheme;
      return IconButton(
        onPressed: onTap,
        tooltip: tooltip,
        iconSize: 16,
        padding: EdgeInsets.zero,
        style: arenaSmallButtonStyle(color, acid: acid),
        icon: ArenaGlyph(glyph, color: _smallInk(color, acid)),
      );
    },
  ),
);

// Flutter Linux exposes button labels to AT-SPI but can omit tooltips.
// Keep a single spoken label and the visual tooltip for pointer users.
Widget arenaLabeledIconButton({
  required String label,
  required VoidCallback? onPressed,
  required Widget icon,
  EdgeInsetsGeometry? padding,
  ButtonStyle? style,
}) => Tooltip(
  message: label,
  excludeFromSemantics: true,
  child: MergeSemantics(
    child: Semantics(
      label: label,
      child: IconButton(
        onPressed: onPressed,
        padding: padding,
        style: style,
        icon: icon,
      ),
    ),
  ),
);
