import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'core/device/ck_protocol.dart';
import 'core/device/device_manager.dart';
import 'core/services/chain_service.dart';
import 'core/services/signing_log.dart';
import 'core/state/wallet_session.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ChainService.init();
  final session = WalletSession();
  await session.load();
  final devices = DeviceManager();

  // Each time the paired device reports its state, compare its signing log
  // with this phone's copy (signatures this phone did not ask for show up).
  DeviceInfo? checked;
  devices.addListener(() {
    final info = devices.info;
    final record = session.record;
    final hello = devices.hello;
    if (info == null || identical(info, checked) || info.log == null || record == null) return;
    if (hello == null || !listEquals(hello.identity, record.deviceIdentity)) return;
    checked = info;
    SigningLog.check(record.address, info);
  });

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: session),
        ChangeNotifierProvider.value(value: devices),
      ],
      child: const CheeseKeeperApp(),
    ),
  );
}
