import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'core/device/device_manager.dart';
import 'core/services/chain_service.dart';
import 'core/state/wallet_session.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ChainService.init();
  final session = WalletSession();
  await session.load();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: session),
        ChangeNotifierProvider(create: (_) => DeviceManager()),
      ],
      child: const CheeseKeeperApp(),
    ),
  );
}
