// PBKDF2 on a background isolate (Android, iOS, desktop, tests).
import 'dart:isolate';
import 'dart:typed_data';

import 'pbkdf2.dart';

Future<Uint8List> pbkdf2Sha256(Uint8List password, Uint8List salt, int iterations, int length) =>
    Isolate.run(() => pbkdf2Sha256Sync(password, salt, iterations, length));
