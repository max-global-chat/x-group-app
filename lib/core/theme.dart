import 'package:flutter/material.dart';

/// Marigold identity — same palette as the live app. Exact user logo is
/// assets/logo.png; never redraw/recolour it.
abstract final class XColors {
  static const cream = Color(0xFFFFFBF2);
  static const plum = Color(0xFF2B1538);
  static const marigold = Color(0xFFF5A623);
  static const burntOrange = Color(0xFFE85D04);
  static const bubbleMine = Color(0xFFFFE3D3);
  static const bubbleTheirs = Color(0xFFFFFFFF);
  static const darkBg = Color(0xFF160A20);
  static const darkSurface = Color(0xFF241233);
}

ThemeData xGroupTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(
    seedColor: XColors.burntOrange,
    brightness: brightness,
    surface: dark ? XColors.darkSurface : XColors.cream,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: dark ? XColors.darkBg : XColors.cream,
    appBarTheme: AppBarTheme(
      backgroundColor: dark ? XColors.darkSurface : XColors.plum,
      foregroundColor: Colors.white,
      elevation: 0,
      shape: const Border(
        bottom: BorderSide(color: XColors.marigold, width: 3),
      ),
    ),
    floatingActionButtonTheme: const FloatingActionButtonThemeData(
      backgroundColor: XColors.burntOrange,
      foregroundColor: Colors.white,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: XColors.burntOrange,
        foregroundColor: Colors.white,
        minimumSize: const Size(48, 48),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: dark ? XColors.darkSurface : Colors.white,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(24)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    ),
  );
}
