# CheeseKeeper security model (protocol 2)

CheeseKeeper is a hobby/educational hardware wallet. It has **not been
audited**. This page explains what it protects against, what it does not, and
how to harden it. Wire-level details are in [PROTOCOL.md](PROTOCOL.md).

## Where things live

| What | Where | Notes |
|---|---|---|
| Wallet private key | ESP32 flash, AES-256-GCM encrypted | Opened only inside the device, for one signature, after a password proof **and** a BOOT press. Never sent back to the phone |
| Device secret `S` | ESP32 flash | 32 random bytes mixed into the key that encrypts the wallet key. Never leaves the device |
| Password verifier `A` | ESP32 flash | Lets the device check password proofs |
| Password | your head | Turned into `A` and the unwrap key `U` with PBKDF2-SHA256, 600 000 iterations |
| Wallet record | phone | Address, public key, salt, iteration count, pinned device identity. **No secret** |
| Recovery phrase | paper, offline | BIP39, path `m/44'/60'/0'/0/0`. Restores everything |

The phone handles the private key only during setup (generated or imported,
sent to the device inside the encrypted session, then wiped from memory) and
when you check your recovery phrase (it derives the address, compares, and
wipes).

## What an attacker needs, case by case

| Attacker has | Result |
|---|---|
| Your phone (unlocked or not) | The record holds no key. Nothing to steal without the device |
| Your phone's storage, copied | Salt and iteration count, but no verifier: a password guess cannot be checked offline without the device |
| The device | Needs the password. Online guessing gets 10 tries with growing delays (up to 1 h), then the device erases itself |
| Device + flash readout (USB, no flash encryption) | Gets `A`, `S` and the wrapped key: **offline password guessing becomes possible** (each guess costs 600 000 PBKDF2 rounds). A strong password is the defence; enable flash encryption (below) |
| Malware on the phone, device nearby | Can capture the password as you type it and ask the device to sign. The device still needs a **physical BOOT press**. The device has no screen, so it cannot show you what it is signing: an unexpected "press the button" prompt is an attack. Never press when you did not just tap Send |
| Radio eavesdropper | Sees only the `hello` handshake and AES-GCM ciphertext. Session keys need the device's identity key; proofs are single-use and bound to the action and the transaction hash |
| Active radio attacker (impostor device) | Before pairing: could pose as your device. Compare the fingerprint the app shows with the one on the device's serial console. After pairing: refused (`wrong_device`) because its identity key differs |
| Active radio attacker (fake phone) | Can connect when your phone is not connected and spend password tries, eventually erasing the device. A denial of service, not a theft: restore from the recovery phrase |
| The recovery phrase | Everything. Keep it offline |

## Design choices

- **The key never leaves the device after setup.** The phone sends the
  device a transaction hash; the device returns an ECDSA signature. The phone
  checks that the signature recovers to the wallet address before
  broadcasting, and that the node's returned hash matches the signed
  transaction.
- **Two-factor wrapping.** The wallet key is encrypted under
  `K = HMAC(U, "ck-wrap-v2" ‖ S)`: it needs the password (`U`) and the device
  (`S`). `U` is sent only with a `sign` request, inside the session, and the
  device checks it before asking for the button.
- **Password checked by the device, counted first.** The failure counter is
  written to flash *before* each proof is checked, so cutting power cannot
  reset it. Lockout: none for two mistakes, then 5 s, 15 s, 30 s, 1 min,
  5 min, 15 min, 1 h; the tenth wrong password erases the device.
- **Proofs bound to their purpose.** `HMAC(A, label ‖ challenge ‖ hash)`: a
  login proof cannot sign; a signing proof only signs the transaction it was
  made for; a challenge works once and expires after 60 s.
- **Encrypted, authenticated session.** Ephemeral P-256 ECDH mixed with the
  device's long-term identity key, HKDF-SHA256, AES-256-GCM with per-direction
  sequence numbers. Replayed, reordered or altered messages end the session.
- **Trust on first use, with a fingerprint.** The app pins the device's
  identity key at pairing and shows its fingerprint (`XXXX-XXXX-XXXX-XXXX`).
  The firmware prints the same fingerprint on the USB serial console at
  boot. Check they match when you pair.
- **Physical confirmation.** Pairing, signing and wiping all need BOOT
  pressed within 30 s while the LED blinks fast. Holding BOOT for 10 s
  factory-resets the device (new identity key).
- **Self-test.** At boot the device checks HMAC-SHA256 (RFC 4231), the RNG,
  AES-GCM (round trip and tamper rejection) and ECDH. It refuses to run on
  failure. The radio starts before key generation because the ESP32 RNG is
  only a true RNG while the radio runs.
- **Standard Ethereum transactions.** EIP-1559 (type 2) when the network has
  a base fee, otherwise legacy EIP-155; low-s signatures (EIP-2). The app
  checks the node's chain id before every signature, so a node that switched
  chains gets nothing signed.
- **Phone hygiene.** Android backups are disabled for the app
  (`allowBackup="false"`), screenshots are blocked in release builds
  (`FLAG_SECURE`), and the app locks after 1–60 minutes idle (default 5) or
  one minute in the background.

## Known limits (read before using real funds)

1. **Blind signing.** The device has no display, so it cannot show the
   recipient or amount. A compromised phone could show you one transaction
   and send another hash. Mitigations: the button press, checking the review
   screen, and keeping the phone clean. A device with a screen would close
   this gap.
2. **ESP32 flash is not encrypted by default.** Someone with the device and a
   USB cable can read flash and then guess the password offline. Enable
   *flash encryption* and *NVS encryption* (ideally *secure boot* too). This
   burns eFuses and cannot be undone; follow Espressif's guides for your chip
   (docs.espressif.com → Security → Flash Encryption / Secure Boot v2) and
   use *Release* mode only when you are sure. Use a long password regardless.
3. **Pairing is trust on first use.** If you skip the fingerprint check, an
   impostor present at pairing time could receive your key.
4. **BLE is not paired at the link layer.** All protection is in the
   application protocol. Anyone in range can connect when your phone is not
   connected (see "fake phone" above).
5. **The simulator is not secure.** Debug builds (and web demo builds made
   with `--dart-define=CK_ALLOW_SIMULATOR=true`) offer a "Simulated
   CheeseKeeper" that runs inside the app. Release phone builds do not.
6. **RPC privacy.** The node you use (a public node by default) sees your
   address and IP. Plain `http://` is allowed only for this machine and
   private LAN addresses (for a local dev chain); everything else must use
   `https://`. Android permits cleartext traffic for that reason.
7. **No audit, no warranty.** Start on Sepolia or a local chain. The app warns
   before switching to Ethereum mainnet.

## Reporting

Open an issue on the repository with details and steps to reproduce.
