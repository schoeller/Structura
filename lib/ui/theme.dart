import 'package:flutter/material.dart';

/// Structura's look — a calm, technical instrument aesthetic in both a dark and
/// a light theme. Instrument-grade, not flashy: the scan is the hero, the chrome
/// stays out of the way. `structuraTheme` is the original dark look;
/// `lightTheme` is its daylight counterpart (same layout, same accents where
/// they still hold contrast on light surfaces).

// — Dark palette (the original look) —
const _bg = Color(0xFF0B0D12);
const _surface = Color(0xFF14171F);
const _accent = Color(0xFF4CC2FF); // depth-sensor cyan
const _accentWarm = Color(0xFFFFB454);

// — Light palette (daylight counterpart) —
/// Cool off-white instead of near-black: keeps the blue-grey technical cast of
/// the dark background without the cave darkness.
const _bgLight = Color(0xFFF6F7F9);

/// Pure white cards lift subtly off the off-white scaffold, mirroring how the
/// dark theme's #14171F cards lift off #0B0D12.
const _surfaceLight = Color(0xFFFFFFFF);

/// Near-black from the same blue-grey family as the dark `_bg` — the dark
/// theme's background colour inverted into ink (≈17:1 on `_surfaceLight`).
const _onSurfaceLight = Color(0xFF1A1D24);

/// The depth-sensor cyan, darkened until it holds ≈4.8:1 on white. The raw
/// #4CC2FF reads at only ~2:1 on light surfaces — fine for a glow on black,
/// illegible as an icon or link on paper.
const _accentLight = Color(0xFF0277BD);

/// The warm amber, darkened the same way (≈5:1 on white) so secondary
/// highlights and warnings stay readable in daylight.
const _accentWarmLight = Color(0xFFB45309);

final ThemeData structuraTheme = ThemeData(
  useMaterial3: true,
  brightness: Brightness.dark,
  scaffoldBackgroundColor: _bg,
  colorScheme: const ColorScheme.dark(
    primary: _accent,
    secondary: _accentWarm,
    surface: _surface,
    onSurface: Color(0xFFE6E9EF),
  ),
  fontFamily: 'SF Pro Text',
  appBarTheme: const AppBarTheme(
    backgroundColor: _bg,
    elevation: 0,
    centerTitle: false,
    titleTextStyle: TextStyle(
      color: Color(0xFFE6E9EF),
      fontSize: 20,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.3,
    ),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      backgroundColor: _accent,
      foregroundColor: Colors.black,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 15),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    ),
  ),
  cardTheme: CardThemeData(
    color: _surface,
    elevation: 0,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
  ),
);

/// Daylight counterpart of [structuraTheme]: identical structure and metrics
/// (same shape radii, spacing scale, type sizes), with light surfaces and the
/// brand accents darkened to the nearest hue that still meets contrast on
/// them. The colour scheme is spelled out — onPrimary/onSecondary/onSurface —
/// so widgets never fall back to a default that presumes the dark look.
final ThemeData lightTheme = ThemeData(
  useMaterial3: true,
  brightness: Brightness.light,
  scaffoldBackgroundColor: _bgLight,
  colorScheme: const ColorScheme.light(
    primary: _accentLight,
    onPrimary: Colors.white, // white on #0277BD ≈ 4.8:1
    secondary: _accentWarmLight,
    onSecondary: Colors.white, // white on #B45309 ≈ 5:1
    surface: _surfaceLight,
    onSurface: _onSurfaceLight,
  ),
  fontFamily: 'SF Pro Text',
  appBarTheme: const AppBarTheme(
    backgroundColor: _bgLight,
    elevation: 0,
    centerTitle: false,
    titleTextStyle: TextStyle(
      color: _onSurfaceLight,
      fontSize: 20,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.3,
    ),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      backgroundColor: _accentLight,
      foregroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 15),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    ),
  ),
  cardTheme: CardThemeData(
    color: _surfaceLight,
    elevation: 0,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
  ),
);

/// Shared spacing scale.
class Insets {
  static const double xs = 6;
  static const double s = 12;
  static const double m = 18;
  static const double l = 28;
}
