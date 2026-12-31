import 'package:flutter/services.dart';

/// Use bundled typefaces for layout assertions and screenshot comparisons.
Future<void> loadArenaFonts() async {
  for (final (family, fonts) in [
    (
      'ArenaSans',
      ['assets/fonts/NotoSans-Regular.ttf', 'assets/fonts/NotoSans-Bold.ttf'],
    ),
    ('ArenaMono', ['assets/fonts/NotoSansMono-Regular.ttf']),
    ('MaterialIcons', ['fonts/MaterialIcons-Regular.otf']),
  ]) {
    final loader = FontLoader(family);
    for (final font in fonts) {
      loader.addFont(rootBundle.load(font));
    }
    await loader.load();
  }
}
