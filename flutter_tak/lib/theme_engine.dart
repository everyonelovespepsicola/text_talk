import 'dart:math';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

class DarkThemePalette {
  final String name;
  final Color backgroundColor;
  final Color cardColor;
  final Color primaryAccent;
  final Color secondaryAccent;

  const DarkThemePalette({
    required this.name,
    required this.backgroundColor,
    required this.cardColor,
    required this.primaryAccent,
    required this.secondaryAccent,
  });
}

class ThemeEngine {
  /// Windows DirectWrite/Skia fails to paint bundled COLRv1 asset glyphs reliably
  /// (rendering blank spans), so use Windows' native color emoji font on Windows
  /// and bundled NotoColorEmoji elsewhere.
  static String get emojiFontFamily =>
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows)
          ? 'Segoe UI Emoji'
          : 'NotoColorEmoji';

  static List<String> get emojiFontFallback =>
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows)
          ? const ['Segoe UI Emoji']
          : const ['NotoColorEmoji', 'Noto Color Emoji'];

  /// Fallback for mixed text inputs (`TextField`): avoid passing `NotoColorEmoji`
  /// on Android/Web because its cmap overrides ASCII space and digit advance widths.
  static List<String>? get textWithEmojiFallback =>
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows)
          ? const ['Segoe UI Emoji']
          : null;

  static const List<DarkThemePalette> themes = [
    DarkThemePalette(
      name: "Tokyo Midnight",
      backgroundColor: Color(0xFF0B0C10),
      cardColor: Color(0xFF141A28),
      primaryAccent: Color(0xFF2196F3),
      secondaryAccent: Color(0xFF4DEAEA),
    ),
    DarkThemePalette(
      name: "New York Cyber",
      backgroundColor: Color(0xFF0D0E12),
      cardColor: Color(0xFF1A1C24),
      primaryAccent: Color(0xFFFFB74D),
      secondaryAccent: Color(0xFFFF5252),
    ),
    DarkThemePalette(
      name: "London Fog",
      backgroundColor: Color(0xFF0A0F14),
      cardColor: Color(0xFF121A22),
      primaryAccent: Color(0xFF64B5F6),
      secondaryAccent: Color(0xFF90A0B0),
    ),
    DarkThemePalette(
      name: "Paris Twilight",
      backgroundColor: Color(0xFF0F0B14),
      cardColor: Color(0xFF1A1224),
      primaryAccent: Color(0xFFBA68C8),
      secondaryAccent: Color(0xFFE040FB),
    ),
    DarkThemePalette(
      name: "Berlin Pulse",
      backgroundColor: Color(0xFF0A140F),
      cardColor: Color(0xFF112219),
      primaryAccent: Color(0xFF69F0AE),
      secondaryAccent: Color(0xFF00E676),
    ),
  ];

  /// Stealth dark-on-dark palette that overrides all city themes while Dark Web / Onion mode is active.
  static const DarkThemePalette onionStealthTheme = DarkThemePalette(
    name: "Onion Dark",
    backgroundColor: Color(0xFF000000),
    cardColor: Color(0xFF0A0A0D),
    primaryAccent: Color(0xFF262630),
    secondaryAccent: Color(0xFF8C8C9E),
  );

  static DarkThemePalette getThemeByName(String name) {
    return themes.firstWhere(
      (t) => t.name == name,
      orElse: () => themes[0],
    );
  }

  static DarkThemePalette getRandomTheme() {
    final rand = Random();
    return themes[rand.nextInt(themes.length)];
  }

  static Color contrastForeground(Color background) {
    return ThemeData.estimateBrightnessForColor(background) == Brightness.light
        ? Colors.black
        : Colors.white;
  }

  static Color nestedSurface(BuildContext context) {
    final theme = Theme.of(context);
    return Color.lerp(theme.cardColor, theme.scaffoldBackgroundColor, 0.35)!;
  }

  static Color inputSurface(BuildContext context) {
    final bg = Theme.of(context).scaffoldBackgroundColor;
    return Color.lerp(bg, Colors.black, 0.18)!;
  }

  static Color accentBorder(BuildContext context) {
    final theme = Theme.of(context);
    return Color.lerp(theme.cardColor, theme.colorScheme.primary, 0.28)!;
  }

  static ThemeData buildTheme(DarkThemePalette palette) {
    final onPrimary = contrastForeground(palette.primaryAccent);
    final subtleSurface = Color.lerp(palette.cardColor, palette.backgroundColor, 0.35)!;
    return ThemeData.dark().copyWith(
      scaffoldBackgroundColor: palette.backgroundColor,
      primaryColor: palette.primaryAccent,
      cardColor: palette.cardColor,
      canvasColor: palette.cardColor,
      dividerColor: Color.lerp(palette.cardColor, palette.primaryAccent, 0.22)!,
      appBarTheme: AppBarTheme(
        backgroundColor: palette.cardColor,
        foregroundColor: Colors.white,
        elevation: 1,
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: palette.cardColor,
        contentTextStyle: const TextStyle(color: Colors.white),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.cardColor,
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          foregroundColor: onPrimary,
          backgroundColor: palette.primaryAccent,
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return palette.name == onionStealthTheme.name
                ? const Color(0xFFD0D0DC)
                : palette.secondaryAccent;
          }
          return const Color(0xFF6E7684);
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return palette.primaryAccent.withValues(alpha: 0.65);
          }
          return subtleSurface;
        }),
      ),
      colorScheme: ColorScheme.dark(
        primary: palette.primaryAccent,
        onPrimary: onPrimary,
        secondary: palette.secondaryAccent,
        onSecondary: contrastForeground(palette.secondaryAccent),
        surface: palette.cardColor,
        surfaceContainerHighest: subtleSurface,
      ),
    );
  }
}
