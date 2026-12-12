# CheeseKeeper security model (protocol 4)

CheeseKeeper is a hobby/educational hardware wallet. It has **not been
audited**. This page explains what it protects against, what it does not, and
how to harden it. Wire-level details are in [PROTOCOL.md](PROTOCOL.md).

## Where things live

| What | Where | Notes |
|---|---|---|
| Wallet private key | ESP32 flash, AES-256-GCM encrypted | Opened only inside the device, for one signature, after a password proof **and** a BOOT press. Never sent back to the phone |
| Device secret `S` | ESP32 flash | 32 random bytes mixed into the key that encrypts the wallet key. Never leaves the device |
| Password verifier `A` | ESP32 flash | Lets the device check password proofs |
| Phone pairing public key | ESP32 flash | The one phone allowed to open a session |
| Payee list | ESP32 flash, AES-256-GCM encrypted under a key from `U` and `S` | The last 64 addresses the device paid. Readable only with the password |
| Signing log head | ESP32 flash | Count and hash chain over every signature. Copy on the phone |
| Cooling-off policy | ESP32 flash | Minutes a first payment to a new address waits (0 = off) |
| Password | your head | Turned into `A` and the unwrap key `U` with PBKDF2-SHA256, 600 000 iterations, mixed with the phone key share |
| Phone key share `K` | Android Keystore (StrongBox or TEE) | HMAC key that never leaves the phone's secure hardware; works only while the phone is unlocked. Software fallback where there is no keystore |
| Wallet record | phone (app-private storage, backups off) | Address, public key, salt, iteration count, pinned device identity, the phone's pairing private key, the name of the share key. **No wallet secret** |
| Recovery phrase | paper, offline | BIP39, path `m/44'/60'/0'/0/0`. Restores everything. Created on the device (firmware 4.2 with a screen), it was only ever on the device's screen |

**Created on the device (recommended, firmware 4.2 with a screen):** the
CheeseKeeper makes the recovery phrase from its own hardware random generator,
shows it only on its screen, checks your paper copy with three questions whose
answers are letters (A/B/C), derives the key and stores it. A wrong answer
starts the quiz over with other words, and three wrong answers throw the
phrase away, so the check cannot be passed by guessing. The phone never
holds the phrase or the private key, not even during setup, so malware on the
phone at setup time learns nothing it could use later.

**Created on the phone, restored or imported:** the phone handles the private
key during setup (sent to the device inside the encrypted session, then wiped
from memory). The phone also handles a phrase whenever you check it in
Settings (it derives the address, compares, and wipes). Settings shows which
kind of wallet you have.

## What an attacker needs, case by case

| Attacker has | Result |
|---|---|
| Your phone (unlocked or not) | The record holds no wallet key. With the pairing key and the unlocked phone the thief can talk to your device, but still needs the password and a physical BOOT press, and gets 10 tries |
| Your phone's storage, copied | Salt, iteration count and the pairing key, but no verifier and no share key (it stays in the keystore): a password guess cannot be checked offline |
| Your password (watched, phished) and the device, but not your phone | Not enough with a phone key share: `A` and `U` also need `K`, which only your phone's secure hardware can use |
| The device alone | Needs the password and the phone share, and from someone in radio range it cannot even be asked: only the paired phone can open a session. Holding BOOT 10 s erases it rather than unlocking it |
| Device + flash readout (USB, no flash encryption) | Gets `A`, `S` and the wrapped key. Without a phone share **offline password guessing becomes possible** (each guess costs 600 000 PBKDF2 rounds); with a hardware share each guess also needs your phone's keystore, which the attacker does not have. Enable flash and NVS encryption anyway (below) |
| Malware on the phone, device nearby | Can capture the password as you type it and use the phone's key share and ask the device to sign. The device still needs a **physical BOOT press**, and it signs only a plain ETH or ERC-20 transfer it decodes itself: no bare hashes, token approvals, permits or other contract calls, which is how most wallet drainers work. What remains possible: a transfer to the attacker's address presented as yours. The attacker's address is one the device never paid, so it shows **NEW PAYEE** (or **LOOKALIKE!** with a 5 s hold if it imitates one you paid), and with cooling-off on, the device will not sign it before the delay. **With the OLED fitted** the device shows the real network, amount and full recipient address from its own decoding before you press: check it against the address you meant to pay. Without a screen it only prints them on its serial console, and an unexpected "press the button" prompt is an attack |
| Someone who can make you hurry ("pay now or lose it") | Cooling-off: a first payment to a new address waits (10 min to 24 h, your choice), and switching the rule off waits too |
| Someone who used the device behind your back (password + share + button) | The signing log on the device moved without your phone: the app shows a **signing log alert** the next time it connects |
| Radio eavesdropper | Sees only the `hello` handshake and AES-GCM ciphertext. Session keys need the device's identity key (and, once paired, the phone's pairing key); proofs are single-use and bound to the action and the transaction |
| Active radio attacker (impostor device) | Before pairing: could pose as your device. Compare the fingerprint the app shows with the ID on the device's screen (the pairing prompt shows it) or serial console. After pairing: refused (`wrong_device`) because its identity key differs |
| Active radio attacker (fake phone) | Before pairing: could pair first (you would notice: your own pairing then fails with `already_provisioned`). After pairing: cannot open a session, so cannot guess passwords or trigger the self-wipe |
| Malware on the phone at setup time | Phone-made wallet: it sees the phrase and owns the wallet forever, whatever the device does later. Device-made wallet: it sees only the public key and the letters you tap, which mean nothing without the screen |
| The recovery phrase | Everything. Keep it offline |

## Design choices

- **Paired over the cable, used over the radio.** A device that is not set
  up keeps Bluetooth off and refuses to pair on any link but its USB cable
  (`cable_only`), so the first key exchange (the device identity the phone
  pins, the phone's pairing key) never crosses the air. Every later session
  over Bluetooth is checked against both keys.
- **The backup quiz cannot be guessed.** Three questions, each with three
  candidates; a wrong answer starts the quiz over with other words, and the
  third throws the phrase away. With a touch screen the answers are tapped
  on the device, so the phone learns nothing about them.

- **The device makes the wallet.** With a screen, the seed comes from the
  ESP32's hardware random generator; the phone's 32 random bytes are mixed in
  with HMAC keyed by the device's draw, so they cannot steer the result. The
  BIP-39/BIP-32 code is checked against the app's at every boot (hash and
  checksum test vectors) and in the tests against random phrases. The quiz
  sends letters, not words, and the letters only count while the question is
  on the screen. Nothing is stored until the backup is checked and BOOT is
  pressed; an abandoned setup is forgotten (RAM only).
- **The key never leaves the device after setup.** The phone sends the
  device the unsigned transaction; the device returns an ECDSA signature.
  The phone checks that the signature recovers to the wallet address before
  broadcasting, and that the node's returned hash matches the signed
  transaction.
- **The device reads what it signs.** It hashes the transaction itself
  (keccak-256), decodes it with a strict RLP parser that accepts exactly one
  encoding per transaction, and refuses anything that is not a plain transfer
  with a chain id (table in PROTOCOL.md). It reports its reading, and the app
  refuses to broadcast if that differs from what the user asked to send.
- **Mutual authentication.** Sessions mix three ECDH results: ephemeral ×
  ephemeral (forward secrecy), the device identity key (the phone knows which
  device it talks to) and, once paired, the phone's pairing key (the device
  knows which phone talks to it). This closes the old "anyone in range can
  burn your ten password tries" hole.
- **Two-factor wrapping.** The wallet key is encrypted under
  `K = HMAC(U, "ck-wrap-v3" ‖ S)`: it needs the password (`U`) and the device
  (`S`). `U` is sent only with a `sign` request, inside the session, and the
  device checks it before asking for the button.
- **Password checked by the device, counted first.** The failure counter is
  written to flash *before* each proof is checked, so cutting power cannot
  reset it. Lockout: none for two mistakes, then 5 s, 15 s, 30 s, 1 min,
  5 min, 15 min, 1 h; the tenth wrong password erases the device.
- **Proofs bound to their purpose.** `HMAC(A, label ‖ challenge ‖ keccak256(tx))`:
  a login proof cannot sign; a signing proof only signs the transaction it
  was made for; a challenge works once and expires after 60 s.
- **Trust on first use, with a fingerprint.** The app pins the device's
  identity key at pairing and shows its fingerprint (`XXXX-XXXX-XXXX-XXXX`).
  The device shows the same fingerprint on its screen (idle and on the
  pairing prompt) and prints it on the USB serial console at boot. Check
  they match when you pair.
- **Physical confirmation.** Pairing, signing, changing the cooling-off
  rule and wiping all need BOOT pressed within 30 s while the LED blinks
  fast. A payment to a lookalike address needs BOOT *held* for 5 s. Holding
  BOOT for 10 s factory-resets the device (new identity key, paired phone
  forgotten).
- **The device remembers whom you paid.** Its encrypted payee list lets it
  mark a recipient as known, new, or a lookalike of one you paid (same first
  and last characters: address poisoning). That judgement is made on the
  device, from its own decoding, so a compromised phone cannot fake it.
- **Cooling-off.** An optional delay for first payments to new addresses,
  enforced by the device. Lengthening it applies at once; shortening it waits
  out the current delay.
- **A log the device cannot hide.** Every signature extends a keccak hash
  chain in flash before it is released; the phone keeps its own copy and
  notices signatures it did not ask for.
- **Phone key share.** The password keys mix in an HMAC key held in the
  phone's StrongBox or TEE (a "blind oracle" in your pocket, without a
  server): password + device is not enough, and copied app data cannot be
  used to guess the password.
- **Self-test.** At boot the device checks HMAC-SHA256 (RFC 4231),
  keccak-256, the RNG, AES-GCM (round trip and tamper rejection) and ECDH. It
  refuses to run on failure. The radio starts before key generation because
  the ESP32 RNG is only a true RNG while the radio runs.
- **Standard primitives only.** PBKDF2, HMAC-SHA256, HKDF, AES-256-GCM, ECDH
  P-256, ECDSA secp256k1 (RFC 6979), keccak-256. Nothing is invented: the
  design is a composition of well-studied pieces, the same way Noise or TLS
  are built.
- **Standard Ethereum transactions.** EIP-1559 (type 2) when the network has
  a base fee, otherwise legacy EIP-155; low-s signatures (EIP-2). The app
  checks the node's chain id before every signature, and the device refuses
  transactions without one.
- **Phone hygiene.** Android backups are disabled for the app
  (`allowBackup="false"`), screenshots are blocked in release builds
  (`FLAG_SECURE`), and the app locks after 1–60 minutes idle (default 5) or
  one minute in the background.

## How it compares

| | CheeseKeeper | Ledger, Trezor Safe | Blockstream Jade | Tangem card |
|---|---|---|---|---|
| Key isolated from the phone/PC | yes | yes | yes | yes |
| Shows the transaction on the device | yes with the optional OLED (full address, amount, fee); else serial console only | yes, own screen | yes, own screen | no (phone shows it) |
| Stored secrets survive a chip readout | the password does with a hardware phone share (the phone's keystore is the oracle); the device alone only with flash + NVS encryption | yes, secure element | yes, with a remote PIN server ("blind oracle") | yes, secure element |
| Signs arbitrary contract calls | never | yes, after showing what it can decode | n/a (Bitcoin only) | yes |
| Flags new and lookalike recipients on the device | yes, from its own payee list | no | no | no |
| Cooling-off for new recipients | yes, enforced by the device | no | no | no |
| Tamper-evident signing log | yes, hash chain checked by the phone | no | no | no |
| Hardware | any ESP32 board + its BOOT button (+ a 3 USD OLED) | custom | ESP32 + screen + camera | NFC smart card |

CheeseKeeper is closest to Jade (ESP32, BLE, companion app). With the OLED
it matches Jade's on-device display; instead of Jade's PIN server it uses the
phone's secure hardware as the oracle, and it refuses every transaction it
cannot fully read. See [NOVELTY.md](NOVELTY.md) for the ideas that set it
apart.

## Known limits (read before using real funds)

1. **The screen is optional.** With the OLED fitted the device shows the
   network, amount, full recipient address and fee from its own decoding, and
   a compromised phone can no longer show you one recipient while the device
   pays another - provided you read the device's screen before pressing BOOT.
   Without it the device can only print them on its serial console. The
   lookalike guard catches addresses that imitate one *this device* paid
   (64 most recent); it cannot know addresses you paid from elsewhere, and
   an attacker's address with no likeness shows simply as NEW PAYEE. The
   device has one button, so it cannot scroll or let you reject explicitly:
   letting the 30 s run out refuses.
2. **ESP32 flash is not encrypted by default.** Someone with the device and a
   USB cable can read flash and then guess the password offline. Enable
   *flash encryption*, *NVS encryption* (the secrets live in NVS, which flash
   encryption alone does not cover) and ideally *secure boot*. On ESP32-S3/C3
   the HMAC peripheral can derive the NVS key from an eFuse key that software
   cannot read. This burns eFuses and cannot be undone; follow Espressif's
   guides for your chip (docs.espressif.com → Security) and use *Release* mode
   only when you are sure. Even then the ESP32 is not a secure element:
   published fault-injection attacks have extracted eFuse keys from some
   ESP32 revisions. Use a long password regardless.
3. **Pairing is trust on first use.** If you skip the fingerprint check, an
   impostor present at pairing time could receive your key (a phone-made
   wallet) or pose as the device that "made" your wallet. Check the ID on the
   screen before pressing BOOT.
4. **A phrase made on the phone stays phone-made.** Restoring it onto the
   device does not undo that the phone once held it. For a phrase no phone has
   seen, create a new wallet on the device and move your funds. A device
   without a screen can only use phone-made or restored wallets.
5. **The pairing key is in app storage, not the Android Keystore.** It only
   decides which phone may talk to the device; the password, the phone key
   share and the button are still required. The share is in the keystore;
   on platforms without one (web, desktop) it falls back to app storage and
   the settings page says so.
6. **Losing the phone means a fresh setup.** The share key cannot be copied
   to a new phone. Restore from the recovery phrase onto a new phone and a
   factory-reset (or new) device.
7. **Cooling-off state is in RAM.** A reboot forgets which payments were
   waiting; that only makes them start waiting again. The policy itself is
   in flash.
8. **The simulator is not secure.** Debug builds (and web demo builds made
   with `--dart-define=CK_ALLOW_SIMULATOR=true`) offer a "Simulated
   CheeseKeeper" that runs inside the app. Release phone builds do not.
9. **RPC privacy.** The node you use (a public node by default) sees your
   address and IP. Plain `http://` is allowed only for this machine and
   private LAN addresses (for a local dev chain); everything else must use
   `https://`. Android permits cleartext traffic for that reason.
10. **No audit, no warranty.** Start on Sepolia or a local chain. The app warns
   before switching to Ethereum mainnet.

## MetaMask (QR hardware wallet)

With MetaMask, MetaMask builds the transaction and broadcasts it; the phone
only relays QR codes between MetaMask and the device. Nothing changes about
who can sign:

- MetaMask gets the **public** account key m/44'/60'/0' (it lists the
  addresses; it can derive no private key). The app checks that its account
  1 is exactly the device's key before showing the code.
- A sign request is untrusted input: anyone can show the phone a QR code.
  The phone parses it with bounds checks and size limits (fuzzed), refuses
  anything but a transaction for this wallet (request fingerprint, path,
  address, chain id, transaction type all checked), and then the same rules
  as any payment apply: the device decodes and displays it, signs only plain
  ETH / ERC-20 transfers, applies payee memory, the lookalike hold and
  cooling-off, and needs the password and a BOOT press.
- **Not signed:** personal messages, EIP-712 typed data (permits) and other
  contract calls. Off-chain signatures that grant token allowances are a
  common way wallets are drained, and the device cannot show what they do.
- The answer carries MetaMask's request ID, so MetaMask accepts it only for
  the request it made. The phone records the transaction (hash predicted
  from the signature) in its history and its signing log.

## How it was tested

- The protocol suite runs against the firmware core and the app's simulator
  (`flutter test`), including every protocol 4 protection.
- `firmware/host/fuzz.cpp` fuzzes the core under AddressSanitizer through
  real encrypted sessions and checks the security rules against an
  independent model after every step (see firmware/README.md, Fuzzing); it
  found that a request waiting for the button outlived a broken session and
  was then answered in clear (fixed in 4.0.1). Seven planted bugs in the
  protections are each caught. A second mode (`fuzz seed`) gives the device
  a screen and mixes wallet creation into the same runs: no word of the
  phrase and not the key may appear in any reply, sealed or not; only the
  right letter counts, and only while the quiz is on the screen; the stored
  key must be the key of the words shown; nothing is stored before the check
  and the press; an ended setup leaves nothing in RAM. Two planted bugs (an
  answer accepted while the words were showing, the phrase added to a reply)
  are caught.
- Wallet creation on the device (`test/device_seed_test.dart`): the
  firmware's BIP-39, PBKDF2-SHA512 and BIP-32 code gives the same phrase,
  seed, key and account key as the app's for 21 phrases; the whole flow
  (words read off the screen, quiz by letter, finish, sign) runs on both
  implementations, with wrong answers, out-of-order requests, reconnects,
  timeouts and a link lost just after the device stores the wallet (the phone
  saves its record first, so it can still open the wallet). On the ESP32 it
  takes 2.2 s and derives the known BIP-39 test key. Every boot checks the
  hashes against full published digests and derives a BIP-32 test vector
  (master key and a hardened child).
- The RLP parser is fuzzed separately, and the app's decoder must agree with
  it on every fuzzed transaction (`test/tx_differential_test.dart`).
- The MetaMask path is checked against MetaMask's own keyring code
  (`test/metamask_compat_test.dart`) and the QR decoder against vectors from
  the reference UR libraries, plus random damaged QR codes.
- Not covered by any of this: the ESP32 platform code (BLE, NVS, PSA crypto
  calls) and the Android Keystore code, which need real hardware. The
  firmware has since been flashed to an ESP32 DevKit (BLE advertising,
  self-test, colour screen); full phone-to-device runs over BLE are manual.

## Reporting

Open an issue on the repository with details and steps to reproduce.
