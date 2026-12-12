// USB cable link to a CheeseKeeper, the link the app pairs over: Web Serial
// in Chrome or Edge on a computer, the app's own USB driver on Android.
// Other builds report it as unsupported.
export 'serial_common.dart';
export 'serial_transport_stub.dart'
    if (dart.library.io) 'serial_transport_native.dart'
    if (dart.library.js_interop) 'serial_transport_web.dart';
