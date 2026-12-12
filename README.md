# CheeseKeeper 🧀

CheeseKeeper is a dual-key Ethereum wallet: an Android app plus a small
ESP32 board that acts as a hardware signer. The private key lives **inside
the ESP32**, encrypted under a key that needs both your password and a secret
that never leaves the device. To spend, the phone sends the device the
unsigned transaction; the device decodes and hashes it itself, checks your
password, waits for you to press its button, signs, and returns only the
signature.

- A stolen phone holds no key and nothing to guess a password against.
- A stolen device needs the password: ten wrong tries (with growing delays)
  and it erases itself. Once paired, it opens a session only for your phone,
  so nobody else in radio range can even try.
- Malware on the phone cannot sign on its own: every signature needs a
  physical press of the device's BOOT button, and the device signs only plain
  ETH and token transfers it can read: no approvals, permits or other
  contract calls (the usual wallet-drainer tricks).
- **The device creates the wallet** (firmware 4.2, with its screen): it
  makes the 12-word recovery phrase from its own random generator and shows
  it only on its screen; you check your paper copy by tapping A, B or C. The
  phone never sees the phrase or the key, not even during setup.
- The 12-word recovery phrase (BIP39, MetaMask/Ledger compatible) restores
  everything if you lose both.
- **Works with MetaMask** as a QR hardware wallet (the same ERC-4527
  protocol Keystone uses): MetaMask holds no key, every MetaMask payment is
  decoded, checked and signed on the CheeseKeeper.

Firmware 4 adds four protections no mainstream hardware wallet ships
([docs/NOVELTY.md](docs/NOVELTY.md)):

- **The device remembers whom you paid.** A first payment shows **NEW
  PAYEE**; an address that only *looks like* one you paid (address
  poisoning) shows **LOOKALIKE!** and needs the button held for 5 s.
- **Cooling-off.** Optionally, a first payment to a new address waits
  (10 min to 24 h) before the device signs it; switching that off waits too.
- **Your phone is a second key.** The password keys mix in a secret from
  the phone's secure hardware (StrongBox / TEE): password + device is not
  enough, and copied app data cannot be used to guess the password.
- **A signing log the device cannot hide.** Every signature extends a hash
  chain the phone checks; if the device signed something your phone did not
  ask for, the app shows an alert.

```
 password ─PBKDF2 600k─► P ─(phone keystore HMAC)─► P' ─┬─► A = HMAC(P',"ck-auth-v3")    password proofs
                                                         └─► U = HMAC(P',"ck-unwrap-v3")  sent only with a sign request
 ESP32:  S = random secret (never leaves)
         wallet key stored as AES-256-GCM( K = HMAC(U, "ck-wrap-v3" ‖ S) )
 phone ⇄ device: encrypted session, P-256 ECDH with the pinned device identity
                 and (once paired) the phone's pairing key, AES-GCM
 payment: phone → unsigned tx + proof + U ─► device decodes it, refuses non-transfers,
          shows "Send X to Y" + KNOWN / NEW PAYEE / LOOKALIKE ─(BOOT pressed)─►
          log head extended ─► signature + its reading + log ─► phone checks, broadcasts
```

Details: [docs/SECURITY.md](docs/SECURITY.md) (threat model, limits),
[docs/PROTOCOL.md](docs/PROTOCOL.md) (wire protocol, version 4) and
[docs/NOVELTY.md](docs/NOVELTY.md) (what is standard here, and the four
protections that are new).

**Project report:** [docs/PROJECT_REPORT.md](docs/PROJECT_REPORT.md) covers the
whole project in one place: audience and market gap, architecture and
algorithms, development history with its failures and fixes, test and fuzzing
results, the real Sepolia payment, 25 attack types with their status,
limitations, targets and the roadmap to a deployable wallet.

## Wallet features

- **Networks:** Sepolia testnet (default, public node), Ethereum mainnet
  (with a warning), a local dev chain (Ganache/Hardhat/Anvil) or any custom
  EVM node. The app reads the node's chain id and re-checks it before every
  signature.
- **Payments:** ETH and ERC-20 tokens. EIP-1559 fees with slow / normal /
  fast choices (legacy gas price on networks without a base fee), exact gas
  estimates, a *MAX* button that leaves room for the fee, and a review screen
  showing recipient, amount, network and the maximum fee before you approve.
- **Tokens:** USDC, USDT and DAI built in for mainnet, USDC for Sepolia; add
  any token by contract address (symbol and decimals are read from the
  contract).
- **Receive:** QR code of your address, or an EIP-681 payment request for a
  specific amount or token. *Send* scans or pastes the same format.
- **History:** per network, with status from the chain and links to the
  block explorer.
- **Protections:** payee memory with a lookalike guard, optional
  cooling-off for new payees, phone key share, signing-log check (all in
  *Settings → Protections*).
- **Security:** auto-lock after 1–60 minutes idle or one minute in the
  background, recovery-phrase check, screenshots blocked and Android backups
  disabled in release builds.
- **The Keeper:** the app's mascot, a wedge of cheese with big eyes
  (`lib/widgets/keeper.dart`, drawn in code). It reacts to what is going on:
  it shuts its eyes while you type your password, watches the payee while
  the device waits for its button, looks alarmed at a lookalike address,
  dozes when nothing is connected and cheers when a payment goes out. The
  status chip in the top bar shows its eyes open while the device is
  connected. The colours (`lib/theme.dart`) come from a cheese cellar:
  cheddar for actions, Gouda wax red for danger.

## What is in this repository

| Path | What it is |
|---|---|
| `lib/` | Flutter app (Android; a web build runs the UI against the simulator for demos) |
| `firmware/cheesekeeper/` | ESP32 firmware (Arduino). `ck_core.*` is the portable protocol/security core |
| `firmware/host/` | Builds the same firmware core for Windows (`ck_sim.exe`) so tests run against the real device logic |
| `firmware/diagnostics/hw_check/` | Flash-first sketch that checks LED, button, crypto, RNG and Bluetooth on a new board |
| `local-chain/` | Local Ethereum test chain (Ganache), a funding script and a test ERC-20 token |
| `test/` | Crypto vectors, protocol tests (firmware core and Dart simulator), wallet logic, end-to-end payments on a local chain |
| `docs/` | Project report, protocol, security, novelty and demo documentation |
| `tool/make_icons.dart` | Draws the Android launcher icons, favicon and web app icons from the mascot (`flutter test tool/make_icons.dart`) |

## Hardware

| Part | Notes |
|---|---|
| ESP32 dev board with Bluetooth LE | ESP32-WROOM-32 "DevKit V1" recommended (has a LED on GPIO 2). ESP32-S3 and ESP32-C3 DevKits also work. ESP32-S2 has no Bluetooth and does **not** work |
| USB cable | Data-capable, for flashing and power |
| Power | Any USB power bank or charger. The device only needs power while you use the wallet |
| Optional: LED + 330 Ω resistor | Only for boards without a user LED (e.g. ESP32-DevKitC): GPIO 2 → resistor → LED → GND |

No other wiring: the confirmation button is the board's own **BOOT** button.
Pins are set in [`firmware/cheesekeeper/ck_config.h`](firmware/cheesekeeper/ck_config.h).

## Quick start

### 1. Flash the firmware

Install the Arduino IDE 2 (or `arduino-cli`), then:

1. Boards Manager: install **esp32 by Espressif Systems**, version **4.x**.
2. Library Manager: install **ArduinoJson** 7.x (by Benoit Blanchon).
3. Optional: open `firmware/diagnostics/hw_check/hw_check.ino`, upload, and
   check the Serial Monitor (115200 baud) says PASS and the LED follows the
   BOOT button.
4. Open `firmware/cheesekeeper/cheesekeeper.ino`, pick your board
   (e.g. *ESP32 Dev Module*), set *Tools → Partition Scheme → Huge APP*, pick
   the port, and upload.

With `arduino-cli`:

```powershell
arduino-cli core install esp32:esp32
arduino-cli lib install ArduinoJson
arduino-cli compile --fqbn esp32:esp32:esp32:PartitionScheme=huge_app firmware/cheesekeeper
arduino-cli upload  --fqbn esp32:esp32:esp32:PartitionScheme=huge_app -p COM5 firmware/cheesekeeper
```

After boot the LED blinks briefly every 2 s: the CheeseKeeper is waiting for
the phone. The device fingerprint you will compare during pairing is on the
screen (if you fitted one) and on the serial console.

**Recommended: add a 0.96" OLED** (SSD1306, 4 wires, about 3 USD). The device
then shows every payment itself - network, amount, full recipient address,
fee - so you never have to trust the phone's screen. Wiring:
[firmware/README.md](firmware/README.md#screen-optional-recommended). LED codes, factory reset and troubleshooting:
[firmware/README.md](firmware/README.md).

### 2. Install the app

Install the APK (`flutter build apk --release`, then
`build/app/outputs/flutter-apk/app-release.apk`) on an Android phone with
Bluetooth LE, or run `flutter run` with the phone connected.

### 3. Set up the wallet

1. **Pairing is over the USB cable only** (firmware 4.3.1): a device that
   is not set up keeps its radio off, and refuses to pair over Bluetooth.
   Plug the board into the phone (Android, with an OTG adapter if needed;
   tap OK when Android asks to let CheeseKeeper use it) or, for the web app,
   into the computer (Chrome or Edge). *Get started* → *Connect*. Compare
   the ID shown with the one on the device's screen.
2. Choose *Create on your CheeseKeeper* (offered when the device has a
   screen), then a password. The device shows your 12 words three at a time:
   write them down, pressing BOOT (or swiping / tapping NEXT) for the next
   three. After word 12 it asks for three of them with three candidates:
   with a touch screen you tap the right word on the device itself (the
   phone learns nothing about it); without one, the matching letter in the
   app. A wrong answer starts the quiz over; three wrong answers throw the
   words away and you start again with new ones.
   Then **press BOOT** to store the wallet. The phone keeps only the address.

   Without a screen: create the wallet on the phone (or restore a recovery
   phrase / import a key), write down and confirm the 12 words, choose a
   password, *Move key into device* → **press BOOT** when the LED blinks fast.
3. Unplug the cable. From then on the app reaches the device over
   **Bluetooth only**: power it from a charger or power bank, keep it nearby,
   and tap its screen or press BOOT if the app cannot find it.

### 4. Get test ETH and send

The app starts on **Sepolia**. Copy your address (Receive tab) into a Sepolia
faucet (the Wallet tab links one), then *Send*: pick the asset, recipient
(paste or scan), amount and fee → review → enter your password → **press
BOOT** → the device signs and the app broadcasts.

To use a local chain instead (instant, unlimited test ETH):

```powershell
cd local-chain
npm install
npm run chain
```

then *Settings → Network → Local dev chain*, RPC `http://<PC IP>:8545`
(Android emulator: `http://10.0.2.2:8545`) → *Connect & verify chain*, and
*Get 10 test ETH* on the Wallet tab. A physical phone needs the port open in
the Windows firewall; see [local-chain/README.md](local-chain/README.md),
which also shows how to deploy a test token.

### 5. Use it with MetaMask

*Use with MetaMask* (Wallet tab) shows the account QR code. In MetaMask
(browser extension or mobile): account menu → add a hardware wallet → the
QR-based option (*QR-based* / *Other QR wallet*) → scan it, tick **Account 1**. Send
from that account as usual: MetaMask shows a QR code, *Scan MetaMask request*
in the app, check the payment (and the device screen), password, **BOOT**,
then let MetaMask scan the answer; MetaMask broadcasts.

CheeseKeeper's protections apply to MetaMask payments too: the device's own
decoding and screen, payee memory, the lookalike hold, cooling-off and the
signing log. It refuses message signing, typed data (permits) and contract
calls it cannot show you; MetaMask then reports the request as rejected.
Walkthrough for showing it: [docs/DEMO.md](docs/DEMO.md).

### Simulator and web demo

Debug builds offer a **Simulated CheeseKeeper** that runs inside the app (no
hardware protection) for trying the flow without a board. Release phone
builds never include it. A browser demo with the simulator:

```powershell
flutter build web --release --dart-define=CK_ALLOW_SIMULATOR=true
```

then serve `build/web` (for example `python -m http.server 8099 -d build/web`).

## Development

Requirements: Flutter 3.24+ (Dart 3.5+; tested with Flutter 3.41), Android
SDK, Node.js 18+ for the local chain; Visual Studio 2019+ (C++) only for the
firmware simulator.

```powershell
flutter pub get
flutter analyze
powershell -ExecutionPolicy Bypass -File firmware\host\build.ps1   # builds ck_sim.exe
flutter test                                                       # all tests
```

- `test/crypto_test.dart`: RFC 4231 HMAC, PBKDF2, HKDF, P-256 ECDH,
  AES-GCM, BIP39/BIP44 vectors, session sealing.
- `test/device_protocol_test.dart`: the protocol and security suite, run
  against the real firmware core (`ck_sim.exe`) and the Dart simulator:
  session handshake and tampering, identity pinning, one-time challenges,
  button requirement and timeout, lockout across reboots, self-erase,
  factory reset, malformed input.
- `test/wallet_logic_test.dart`: amounts, EIP-681 requests, ERC-20 encoding,
  network URL policy, transaction building, history format.
- `test/wallet_v4_test.dart`: protocol 4 through the app's wallet service:
  the phone key share (the password alone no longer works), the phone's
  copy of the signing log (spots signatures it did not ask for, recognises
  its own lost replies), cooling-off, and cleanup on erase.
- `test/tx_differential_test.dart`: 30,000 fuzzed transactions decoded by
  the firmware and by the app must get the same verdict and reading (runs
  once `firmware/host/fuzz.ps1` has built the fuzzer).
- `test/metamask_qr_test.dart`: the QR layer for MetaMask: CBOR, bytewords,
  animated fountain-coded QR codes against vectors from the reference
  libraries (frames missed, out of order, fountain frames only), the
  ERC-4527 payloads, the requests the phone refuses, and fuzzed QR input.
- `test/metamask_compat_test.dart`: end to end against **MetaMask's own
  keyring code** (`@metamask/eth-qr-keyring`, driven by
  `tool/metamask_compat/keyring.mjs`): MetaMask pairs with the app's QR code
  and lists the device's address; its animated sign requests (EIP-1559,
  legacy, a USDC transfer) are scanned with frames dropped, signed by the
  device (firmware core and simulator) and turned by MetaMask into valid
  transactions from the wallet with the hash the app predicted; an
  `approve()` and a message are refused. Needs Node.js and `npm install` in
  `tool/metamask_compat` (skipped otherwise).
- `test/chain_integration_test.dart`: on a local chain, creates a wallet in
  the device, funds it, sends ETH (EIP-1559) and an ERC-20 token signed by
  the device, and checks balances, history and the wrong-chain guard
  (skipped when no chain is running).

The protocol suite also covers protocols 3 and 4: only the paired phone
gets a session, the device decodes what it signs (ETH, ERC-20, legacy, a
256-bit two-block transaction) and refuses contract calls, approvals,
creation, pre-EIP-155 and malformed encodings, with the app's parser agreeing
on every case; payees are classified new / known / lookalike (a short press
does not sign a lookalike, a 5 s hold does), cooling-off delays new payees
and weaker rules, and the signing log follows its hash chain across reboots.
The screen suite checks the OLED text the firmware draws for each of these.

## Status and limits

This is a hobby/educational hardware wallet, not an audited product. The
device decodes every transaction and shows it on its own OLED screen when
one is fitted; without a screen it can only print it on the serial console,
and the phone's review screen is your check. Read [docs/SECURITY.md](docs/SECURITY.md) before
trusting it with real funds; in particular, enable ESP32 flash encryption for
anything beyond testing.
