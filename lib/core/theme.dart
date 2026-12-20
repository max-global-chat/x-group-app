import 'package:flutter/material.dart';

/// X Group identity: exact user logo in assets/logo.png plus marigold
/// accents, with a familiar chat palette (green own-bubbles, blue
/// ticks) in light and dark. Never redraw/recolour the logo.
abstract final class XColors {
  static const cream = Color(0xFFFFFBF2);
  static const plum = Color(0xFF2B1538);
  static const marigold = Color(0xFFF5A623);
  static const burntOrange = Color(0xFFE85D04);
  static const chatGreen = Color(0xFF00A884);

  /// Darker green for filled buttons / small text on light
  /// surfaces: white on chatGreen is ~3.0:1, white on this is
  /// ~4.8:1 (WCAG AA for normal text).
  static const buttonGreen = Color(0xFF008069);
  static const sendGreen = Color(0xFF25D366);
  static const bubbleMine = Color(0xFFD9FDD3);
  static const bubbleMineDark = Color(0xFF005C4B);
  static const bubbleTheirs = Color(0xFFFFFFFF);
  static const bubbleTheirsDark = Color(0xFF1F2C34);
  static const chatBg = Color(0xFFEFEAE2);
  static const chatBgDark = Color(0xFF0B141A);
  static const headerDark = Color(0xFF111B21);
  static const composerDark = Color(0xFF1F2C34);
  static const tickBlue = Color(0xFF53BDEB);

  /// Read ticks on the light own-bubble (#D9FDD3): tickBlue is
  /// ~1.9:1 there; this is ~4:1. Dark keeps tickBlue (~3.6:1
  /// on #005C4B, fine for a non-text glyph).
  static const tickBlueLight = Color(0xFF0277BD);
  static const darkBg = Color(0xFF0B141A);
  static const darkSurface = Color(0xFF111B21);
  static const mutedDark = Color(0xFFA7B8C0); // ~6:1 on dark surfaces
  static const mutedLight = Color(
    0xFF54656F,
  ); // ~6:1 on white, ~5:1 on bubble tints
}

/// User-selectable chat wallpaper. [doodle] is an original pattern
/// drawn in code; [marigold] keeps the X Group brand tint;
/// [plain] is a flat chat background.
enum ChatWallpaper {
  doodle,
  plain,
  marigold;

  static ChatWallpaper parse(String? value) => switch (value) {
    'plain' => ChatWallpaper.plain,
    'marigold' => ChatWallpaper.marigold,
    _ => ChatWallpaper.doodle,
  };
}

ThemeData xGroupTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: XColors.burntOrange,
        brightness: brightness,
        surface: dark ? XColors.darkSurface : Colors.white,
      ).copyWith(
        primary: XColors.buttonGreen,
        onPrimary: Colors.white,
        secondary: XColors.marigold,
        onSurface: dark ? const Color(0xFFE9EDEF) : const Color(0xFF111B21),
        onSurfaceVariant: dark ? XColors.mutedDark : XColors.mutedLight,
        outlineVariant: dark
            ? const Color(0xFF222D34)
            : const Color(0xFFE9EDEF),
      );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: dark ? XColors.darkBg : Colors.white,
    appBarTheme: AppBarTheme(
      backgroundColor: dark ? XColors.headerDark : Colors.white,
      foregroundColor: dark ? Colors.white : const Color(0xFF111B21),
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        color: dark ? Colors.white : const Color(0xFF111B21),
        fontSize: 20,
        fontWeight: FontWeight.w700,
      ),
      shape: const Border(
        bottom: BorderSide(color: XColors.marigold, width: 2),
      ),
    ),
    floatingActionButtonTheme: const FloatingActionButtonThemeData(
      backgroundColor: XColors.marigold,
      foregroundColor: Color(0xFF2B1538),
      shape: CircleBorder(),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: XColors.buttonGreen,
        foregroundColor: Colors.white,
        minimumSize: const Size(48, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: dark ? XColors.composerDark : const Color(0xFFF0F2F5),
      hintStyle: TextStyle(
        color: dark ? XColors.mutedDark : XColors.mutedLight,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(24),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(24),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(24),
        borderSide: const BorderSide(color: XColors.chatGreen, width: 1.4),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    ),
    listTileTheme: ListTileThemeData(
      iconColor: dark ? XColors.mutedDark : XColors.mutedLight,
      titleTextStyle: TextStyle(
        color: dark ? const Color(0xFFE9EDEF) : const Color(0xFF111B21),
        fontSize: 16,
      ),
      subtitleTextStyle: TextStyle(
        color: dark ? XColors.mutedDark : XColors.mutedLight,
        fontSize: 13.5,
      ),
    ),
    dividerTheme: DividerThemeData(
      color: dark ? const Color(0xFF222D34) : const Color(0xFFE9EDEF),
      thickness: 1,
      space: 1,
    ),
    tabBarTheme: TabBarThemeData(
      labelColor: dark ? XColors.sendGreen : XColors.buttonGreen,
      unselectedLabelColor: dark ? XColors.mutedDark : XColors.mutedLight,
      indicatorColor: dark ? XColors.sendGreen : XColors.buttonGreen,
      indicatorSize: TabBarIndicatorSize.tab,
      dividerColor: dark ? const Color(0xFF222D34) : const Color(0xFFE9EDEF),
      labelStyle: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
    ),
    badgeTheme: const BadgeThemeData(
      backgroundColor: XColors.sendGreen,
      textColor: Color(0xFF111B21),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: dark ? XColors.headerDark : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      showDragHandle: false,
    ),
    chipTheme: ChipThemeData(
      backgroundColor: dark ? XColors.composerDark : const Color(0xFFF0F2F5),
      side: BorderSide.none,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
  );
}
