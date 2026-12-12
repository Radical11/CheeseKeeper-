import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'core/state/wallet_session.dart';
import 'features/login/login_page.dart';
import 'features/navigation/main_nav_shell.dart';
import 'features/setup/setup_flow.dart';
import 'theme.dart';
import 'widgets/keeper.dart';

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
    KeeperCloset.instance.load();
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
    // Any touch counts as activity for the auto-lock timer. The Keeper's
    // eyes follow the finger (or mouse).
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        context.read<WalletSession>().touch();
        KeeperGaze.update(e.position);
      },
      onPointerMove: (e) => KeeperGaze.update(e.position),
      onPointerHover: (e) => KeeperGaze.update(e.position),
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
      return const Scaffold(body: Center(child: Keeper(size: 120, mood: KeeperMood.thinking)));
    }
    if (_inSetup || !session.hasWallet) {
      _inSetup = true;
      return const SetupFlow();
    }
    return const LoginPage();
  }
}
