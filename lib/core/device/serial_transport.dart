// USB cable link to a CheeseKeeper: Web Serial in Chrome or Edge on a
// computer. Other builds get a stub that reports it as unsupported.
export 'serial_common.dart';
export 'serial_transport_stub.dart' if (dart.library.js_interop) 'serial_transport_web.dart';
