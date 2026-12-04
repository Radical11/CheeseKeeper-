import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../core/device/device_manager.dart';
import '../../core/state/wallet_session.dart';
import '../dashboard/dashboard_page.dart';
import '../dashboard/history_page.dart';
import '../dashboard/receive_page.dart';
import '../dashboard/send_page.dart';
import '../settings/settings_page.dart';

class MainNavShell extends StatefulWidget {
  const MainNavShell({super.key});

  /// Lets child pages switch tabs, e.g. the dashboard's Send button.
  static void goTo(BuildContext context, int index) =>
      context.findAncestorStateOfType<_MainNavShellState>()?._select(index);

  static const int dashboard = 0, send = 1, receive = 2, history = 3, settings = 4;

  @override
  State<MainNavShell> createState() => _MainNavShellState();
}

class _MainNavShellState extends State<MainNavShell> {
  int _index = 0;
  // Bumped to make the dashboard/history reload after a send.
  int _refresh = 0;

  void _select(int i) {
    setState(() {
      _index = i;
      _refresh++;
    });
    // Keep the device status (e.g. wrong-password counter) current.
    final dm = context.read<DeviceManager>();
    if (i == MainNavShell.settings && dm.isConnected) {
      dm.refreshInfo().then((_) {}, onError: (Object _) {}); // best effort
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<WalletSession>();
    if (!session.loggedIn) return const StartupGate();
    final pages = [
      DashboardPage(key: ValueKey('dash$_refresh')),
      const SendPage(),
      const ReceivePage(),
      HistoryPage(key: ValueKey('hist$_refresh')),
      const SettingsPage(),
    ];
    return Scaffold(
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: _select,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.dashboard_outlined), selectedIcon: Icon(Icons.dashboard), label: 'Wallet'),
          NavigationDestination(icon: Icon(Icons.send_outlined), selectedIcon: Icon(Icons.send), label: 'Send'),
          NavigationDestination(icon: Icon(Icons.qr_code_2_outlined), selectedIcon: Icon(Icons.qr_code_2), label: 'Receive'),
          NavigationDestination(icon: Icon(Icons.history_outlined), selectedIcon: Icon(Icons.history), label: 'History'),
          NavigationDestination(icon: Icon(Icons.settings_outlined), selectedIcon: Icon(Icons.settings), label: 'Settings'),
        ],
      ),
    );
  }
}
