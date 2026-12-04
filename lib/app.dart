import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'core/state/wallet_session.dart';
import 'features/login/login_page.dart';
import 'features/navigation/main_nav_shell.dart';
import 'features/setup/setup_flow.dart';

class CheeseKeeperApp extends StatefulWidget {
  const CheeseKeeperApp({super.key});

  @override
  State<CheeseKeeperApp> createState() => _CheeseKeeperAppState();
}

class _CheeseKeeperAppState extends State<CheeseKeeperApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final session = context.read<WalletSession>();
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      session.onBackground();
    } else if (state == AppLifecycleState.resumed) {
      session.onForeground();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Any touch counts as activity for the auto-lock timer.
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => context.read<WalletSession>().touch(),
      child: MaterialApp(
        title: 'CheeseKeeper',
        theme: buildCheeseKeeperTheme(),
        debugShowCheckedModeBanner: false,
        home: const StartupGate(),
        routes: {
          '/login': (_) => const LoginPage(),
          '/setup': (_) => const SetupFlow(),
          '/main': (_) => const MainNavShell(),
        },
      ),
    );
  }
}

/// Sends the user to setup (no wallet on this phone yet) or to login.
class StartupGate extends StatefulWidget {
  const StartupGate({super.key});

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> {
  // Once setup has started it stays on screen until it finishes, even
  // though pairing creates the wallet (which would otherwise switch this
  // gate to the login page before the "done" step is shown).
  bool _inSetup = false;

  @override
  Widget build(BuildContext context) {
    final session = context.watch<WalletSession>();
    if (!session.loaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_inSetup || !session.hasWallet) {
      _inSetup = true;
      return const SetupFlow();
    }
    return const LoginPage();
  }
}

ThemeData buildCheeseKeeperTheme() {
  const primaryGold = Color(0xFFDAA520);
  const darkBackground = Color(0xFF0F1419);
  const cardBackground = Color(0xFF1C2128);
  const surfaceVariant = Color(0xFF252B35);
  const textPrimary = Color(0xFFF5F5DC);
  const textSecondary = Color(0xFFA5A5A5);
  const accentOrange = Color(0xFFCD853F);
  const borderColor = Color(0xFF2A2F38);
  const errorColor = Color(0xFFCF6679);

  OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: c, width: w),
      );

  return ThemeData(
    brightness: Brightness.dark,
    colorScheme: ColorScheme.dark(
      primary: primaryGold,
      primaryContainer: primaryGold.withValues(alpha: 0.3),
      secondary: accentOrange,
      secondaryContainer: accentOrange.withValues(alpha: 0.3),
      surface: cardBackground,
      surfaceContainerHighest: surfaceVariant,
      outline: borderColor,
      error: errorColor,
      onPrimary: const Color(0xFF1A1A1A),
      onPrimaryContainer: primaryGold,
      onSecondary: Colors.white,
      onSecondaryContainer: accentOrange,
      onSurface: textPrimary,
      onSurfaceVariant: textSecondary,
      onError: Colors.white,
    ),
    scaffoldBackgroundColor: darkBackground,
    appBarTheme: AppBarTheme(
      backgroundColor: cardBackground.withValues(alpha: 0.8),
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: const TextStyle(
          color: textPrimary, fontSize: 20, fontWeight: FontWeight.w600, letterSpacing: 0.5),
      iconTheme: const IconThemeData(color: primaryGold, size: 24),
      actionsIconTheme: const IconThemeData(color: primaryGold, size: 22),
      centerTitle: true,
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: primaryGold,
        foregroundColor: const Color(0xFF1A1A1A),
        disabledBackgroundColor: surfaceVariant,
        shadowColor: primaryGold.withValues(alpha: 0.3),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        elevation: 4,
        textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, letterSpacing: 0.5),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: primaryGold,
        side: BorderSide(color: primaryGold.withValues(alpha: 0.6)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: primaryGold,
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: surfaceVariant,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: border(borderColor),
      enabledBorder: border(borderColor.withValues(alpha: 0.7)),
      focusedBorder: border(primaryGold, 2),
      errorBorder: border(errorColor),
      focusedErrorBorder: border(errorColor, 2),
      labelStyle: const TextStyle(color: textSecondary, fontSize: 14, fontWeight: FontWeight.w500),
      hintStyle: TextStyle(color: textSecondary.withValues(alpha: 0.7), fontSize: 14),
      floatingLabelStyle:
          const TextStyle(color: primaryGold, fontSize: 14, fontWeight: FontWeight.w600),
    ),
    cardTheme: CardThemeData(
      color: cardBackground,
      shadowColor: Colors.black.withValues(alpha: 0.3),
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: borderColor.withValues(alpha: 0.5), width: 0.5),
      ),
      margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
    ),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      backgroundColor: cardBackground,
      selectedItemColor: primaryGold,
      unselectedItemColor: textSecondary,
      type: BottomNavigationBarType.fixed,
      elevation: 12,
      selectedLabelStyle:
          const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 0.5),
      unselectedLabelStyle: TextStyle(
          fontSize: 11, fontWeight: FontWeight.w500, color: textSecondary.withValues(alpha: 0.8)),
    ),
    textTheme: const TextTheme(
      displayLarge: TextStyle(color: textPrimary, fontSize: 28, fontWeight: FontWeight.bold),
      displayMedium: TextStyle(color: textPrimary, fontSize: 22, fontWeight: FontWeight.w600),
      bodyLarge: TextStyle(color: textPrimary, fontSize: 16),
      bodyMedium: TextStyle(color: textSecondary, fontSize: 14),
    ),
  );
}
