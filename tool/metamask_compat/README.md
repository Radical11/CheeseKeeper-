# MetaMask compatibility checks

Runs MetaMask's own QR hardware-wallet code against the CheeseKeeper app, so
compatibility is tested against the real thing rather than a reading of the
spec.

```powershell
cd tool/metamask_compat
npm install
cd ../..
flutter test test/metamask_compat_test.dart   # MetaMask's keyring <-> app <-> device
node tool/metamask_compat/vectors.mjs test/fixtures/ur_vectors.json   # regenerate QR vectors
```

- `keyring.mjs`: drives `@metamask/eth-qr-keyring` (the keyring inside
  MetaMask) over stdin/stdout for `test/metamask_compat_test.dart`: pairing
  with the app's account QR code, animated sign requests encoded by
  `@ngraveio/bc-ur`, and checking the signed transactions MetaMask builds
  from the app's answers.
- `vectors.mjs`: writes the animated-QR and eth-sign-request vectors used by
  `test/metamask_qr_test.dart` (which runs without Node).
