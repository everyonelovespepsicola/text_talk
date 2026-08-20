import 'dart:math';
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

  static ThemeData buildTheme(DarkThemePalette palette) {
    return ThemeData.dark().copyWith(
      scaffoldBackgroundColor: palette.backgroundColor,
      primaryColor: palette.primaryAccent,
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          foregroundColor: Colors.white,
          backgroundColor: palette.primaryAccent,
        ),
      ),
      colorScheme: ColorScheme.dark(
        primary: palette.primaryAccent,
        secondary: palette.secondaryAccent,
        surface: palette.cardColor,
      ),
    );
  }
}
