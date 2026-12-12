// No USB cable link in this build (it needs Web Serial: Chrome or Edge).
import 'ck_protocol.dart';
import 'serial_common.dart';

/// A serial port the user picked (Web Serial only).
class UsbPort {
  UsbPort._();
  String get label => 'USB';
}

class SerialTransport implements CkTransport {
  SerialTransport._();

  static bool get supported => false;
  static Future<UsbPort?> choose() async => null;
  static Future<List<UsbPort>> granted() async => const [];
  static Future<SerialTransport> open(UsbPort port, {Duration answerTimeout = const Duration(seconds: 12)}) =>
      throw UsbLinkException('A USB cable link needs Chrome or Edge on a computer.');

  @override
  Stream<String> get lines => const Stream.empty();
  @override
  Future<void> sendLine(String line) async => throw CkDeviceException('disconnected');
  @override
  Future<void> get done => Future.value();
  @override
  bool get isConnected => false;
  @override
  String get name => 'CheeseKeeper (USB)';
  @override
  String get id => usbDeviceId;
  @override
  Future<void> close() async {}
}
