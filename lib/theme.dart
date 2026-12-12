import 'package:flutter/material.dart';

/// The cheese-cellar palette: cave-aged rind for the dark surfaces, cheddar
/// for actions, Gouda wax for danger, chives for "all good", blue-cheese
/// veins for information.
class CkColors {
  CkColors._();

  static const cellar = Color(0xFF221B13); // page background
  static const rind = Color(0xFF2F261B); // cards, bars, dialogs
  static const rindHigh = Color(0xFF3B3024); // inputs, raised surfaces
  static const rindEdge = Color(0xFF574833); // outlines
  static const cheddar = Color(0xFFFFC83D); // primary
  static const cheddarDeep = Color(0xFFE9A62B); // cheese holes
  static const holeShadow = Color(0xFFC98A1E);
  static const curd = Color(0xFFFFE89A); // light cut face
  static const brie = Color(0xFFFFF5DD); // main text
  static const parchment = Color(0xFFC9B894); // secondary text
  static const ink = Color(0xFF24190E); // outlines, text on cheddar
  static const wax = Color(0xFFE5473E); // danger
  static const chive = Color(0xFF9DCB6A); // success
  static const vein = Color(0xFF8DB0CF); // information
}

ThemeData buildCheeseKeeperTheme() {
  OutlineInputBorder border(Color color, [double width = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: color, width: width),
      );
  const heading = TextStyle(color: CkColors.brie, fontWeight: FontWeight.w800, letterSpacing: -0.4);

  return ThemeData(
    brightness: Brightness.dark,
    colorScheme: const ColorScheme.dark(
      primary: CkColors.cheddar,
      onPrimary: CkColors.ink,
      primaryContainer: Color(0xFF5A4518),
      onPrimaryContainer: CkColors.cheddar,
      secondary: CkColors.vein,
      onSecondary: CkColors.ink,
      secondaryContainer: Color(0xFF2C3A47),
      onSecondaryContainer: CkColors.vein,
      tertiary: CkColors.chive,
      onTertiary: CkColors.ink,
      error: CkColors.wax,
      onError: CkColors.brie,
      surface: CkColors.rind,
      onSurface: CkColors.brie,
      onSurfaceVariant: CkColors.parchment,
      surfaceContainerLowest: CkColors.cellar,
      surfaceContainerLow: CkColors.rind,
      surfaceContainer: CkColors.rind,
      surfaceContainerHigh: CkColors.rindHigh,
      surfaceContainerHighest: CkColors.rindHigh,
      outline: CkColors.rindEdge,
      outlineVariant: Color(0xFF453827),
    ),
    scaffoldBackgroundColor: CkColors.cellar,
    // The same gentle zoom between pages everywhere (web included).
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: ZoomPageTransitionsBuilder(),
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.windows: ZoomPageTransitionsBuilder(),
      TargetPlatform.linux: ZoomPageTransitionsBuilder(),
      TargetPlatform.fuchsia: ZoomPageTransitionsBuilder(),
    }),
    canvasColor: CkColors.cellar,
    dividerColor: CkColors.rindEdge,
    appBarTheme: const AppBarTheme(
      backgroundColor: CkColors.cellar,
      foregroundColor: CkColors.brie,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      centerTitle: false,
      titleTextStyle: TextStyle(
          color: CkColors.brie, fontSize: 22, fontWeight: FontWeight.w800, letterSpacing: -0.4),
      iconTheme: IconThemeData(color: CkColors.cheddar, size: 24),
      actionsIconTheme: IconThemeData(color: CkColors.cheddar, size: 22),
    ),
    textTheme: TextTheme(
      displayLarge: heading.copyWith(fontSize: 40, height: 1.1),
      displayMedium: heading.copyWith(fontSize: 28, height: 1.2),
      headlineSmall: heading.copyWith(fontSize: 22),
      titleLarge: heading.copyWith(fontSize: 20, letterSpacing: -0.2),
      titleMedium: const TextStyle(color: CkColors.brie, fontSize: 16, fontWeight: FontWeight.w700),
      bodyLarge: const TextStyle(color: CkColors.brie, fontSize: 16, height: 1.4),
      bodyMedium: const TextStyle(color: CkColors.parchment, fontSize: 14, height: 1.45),
      bodySmall: const TextStyle(color: CkColors.parchment, fontSize: 12, height: 1.4),
      labelLarge: const TextStyle(fontWeight: FontWeight.w700),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: CkColors.cheddar,
        foregroundColor: CkColors.ink,
        disabledBackgroundColor: CkColors.rindHigh,
        disabledForegroundColor: CkColors.parchment,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 17),
        textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: CkColors.cheddar,
        side: BorderSide(color: CkColors.cheddar.withValues(alpha: 0.55), width: 1.5),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 15),
        textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: CkColors.cheddar,
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(style: IconButton.styleFrom(foregroundColor: CkColors.cheddar)),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: CkColors.rindHigh,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: border(CkColors.rindEdge),
      enabledBorder: border(CkColors.rindEdge),
      focusedBorder: border(CkColors.cheddar, 2),
      errorBorder: border(CkColors.wax),
      focusedErrorBorder: border(CkColors.wax, 2),
      labelStyle: const TextStyle(color: CkColors.parchment, fontSize: 14, fontWeight: FontWeight.w500),
      hintStyle: TextStyle(color: CkColors.parchment.withValues(alpha: 0.6), fontSize: 14),
      floatingLabelStyle: const TextStyle(color: CkColors.cheddar, fontSize: 14, fontWeight: FontWeight.w700),
      suffixIconColor: CkColors.parchment,
    ),
    cardTheme: CardThemeData(
      color: CkColors.rind,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: CkColors.rindEdge),
      ),
      margin: const EdgeInsets.symmetric(vertical: 6),
    ),
    listTileTheme: const ListTileThemeData(iconColor: CkColors.cheddar, textColor: CkColors.brie),
    dialogTheme: DialogThemeData(
      backgroundColor: CkColors.rind,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: CkColors.rindEdge),
      ),
      titleTextStyle: heading.copyWith(fontSize: 21),
      contentTextStyle: const TextStyle(color: CkColors.brie, fontSize: 15, height: 1.45),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: CkColors.rind,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: CkColors.rindEdge,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: CkColors.rind,
      surfaceTintColor: Colors.transparent,
      indicatorColor: CkColors.cheddar,
      elevation: 0,
      height: 70,
      iconTheme: WidgetStateProperty.resolveWith((s) => IconThemeData(
          color: s.contains(WidgetState.selected) ? CkColors.ink : CkColors.parchment, size: 24)),
      labelTextStyle: WidgetStateProperty.resolveWith((s) => TextStyle(
          fontSize: 12,
          fontWeight: s.contains(WidgetState.selected) ? FontWeight.w800 : FontWeight.w500,
          color: s.contains(WidgetState.selected) ? CkColors.brie : CkColors.parchment)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: CkColors.brie,
      contentTextStyle: const TextStyle(color: CkColors.ink, fontSize: 14, fontWeight: FontWeight.w600),
      actionTextColor: CkColors.ink,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: CkColors.cheddar,
      linearTrackColor: CkColors.rindHigh,
      circularTrackColor: Colors.transparent,
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? CkColors.ink : CkColors.parchment),
      trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? CkColors.cheddar : CkColors.rindHigh),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? CkColors.cheddar.withValues(alpha: 0.18) : Colors.transparent),
        foregroundColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? CkColors.cheddar : CkColors.brie),
        side: const WidgetStatePropertyAll(BorderSide(color: CkColors.rindEdge)),
      ),
    ),
    chipTheme: const ChipThemeData(
      backgroundColor: CkColors.rindHigh,
      side: BorderSide(color: CkColors.rindEdge),
      labelStyle: TextStyle(color: CkColors.brie, fontWeight: FontWeight.w600),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: CkColors.cheddar,
      selectionColor: CkColors.cheddar.withValues(alpha: 0.35),
      selectionHandleColor: CkColors.cheddar,
    ),
  );
}
