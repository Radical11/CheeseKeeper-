// Shared by the USB cable transport on every platform.

/// The device id a wallet set up over the USB cable is saved with. The
/// device's pinned identity key, not this id, proves which device it is.
const String usbDeviceId = 'usb';

class UsbLinkException implements Exception {
  UsbLinkException(this.message);
  final String message;
  @override
  String toString() => message;
}
