// PBKDF2 in a browser: WebCrypto's native implementation, which runs off the
// UI thread (a web app has no isolates, so the Dart version would freeze the
// page for the whole derivation). Without WebCrypto (a page served over
// plain http from another machine) the Dart version runs instead.
import 'dart:js_interop';
import 'dart:typed_data';

import 'pbkdf2.dart';

@JS('crypto')
external _Crypto? get _crypto;

extension type _Crypto._(JSObject _) implements JSObject {
  external _Subtle? get subtle;
}

extension type _Subtle._(JSObject _) implements JSObject {
  external JSPromise<JSObject> importKey(
      String format, JSUint8Array keyData, String algorithm, bool extractable, JSArray<JSString> usages);
  external JSPromise<JSArrayBuffer> deriveBits(_Pbkdf2Params algorithm, JSObject baseKey, int length);
}

extension type _Pbkdf2Params._(JSObject _) implements JSObject {
  external factory _Pbkdf2Params({String name, String hash, JSUint8Array salt, int iterations});
}

Future<Uint8List> pbkdf2Sha256(Uint8List password, Uint8List salt, int iterations, int length) async {
  final subtle = _crypto?.subtle;
  if (subtle != null && password.isNotEmpty) {
    try {
      final key = await subtle
          .importKey('raw', Uint8List.fromList(password).toJS, 'PBKDF2', false, ['deriveBits'.toJS].toJS)
          .toDart;
      final bits = await subtle
          .deriveBits(
              _Pbkdf2Params(name: 'PBKDF2', hash: 'SHA-256', salt: Uint8List.fromList(salt).toJS, iterations: iterations),
              key,
              length * 8)
          .toDart;
      return Uint8List.fromList(bits.toDart.asUint8List());
    } catch (_) {
      // Fall through to the Dart version.
    }
  }
  return pbkdf2Sha256Sync(password, salt, iterations, length);
}
