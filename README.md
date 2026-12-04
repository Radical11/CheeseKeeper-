# CheeseKeeper 🧀

CheeseKeeper is a dual-key Ethereum wallet: an Android app plus a small
ESP32 board that acts as a hardware key. Spending needs **both**:

- **the phone**, which stores the wallet encrypted, and
- **the CheeseKeeper** (ESP32), which holds a random device secret and only
  releases it after it has checked your password **and** you have pressed
  its button.

A stolen phone is useless without the device. A stolen device is useless
without the phone and the password. A malware-infected phone cannot sign
on its own, because the device waits for a physical button press. Ten wrong
passwords make the device erase itself. A 12-word recovery phrase
(BIP39, MetaMask/Ledger compatible) restores everything if you lose both.

```
 password ──PBKDF2──► P ──┬─► A = HMAC(P,"ck-auth-v1")  ──► stored on the ESP32 (checks the password)
                          └─► E = HMAC(P,"ck-enc-v1")   ──► stays on the phone
 ESP32 random secret S ───────────────────────────────────► released only after proof + button press
 wallet key = AES-256-GCM-decrypt( vault, key = HMAC(E, "ck-wrap-v1" ‖ S) )
```

Details: [docs/SECURITY.md](docs/SECURITY.md) (threat model, limits) and
[docs/PROTOCOL.md](docs/PROTOCOL.md) (BLE protocol).

## What is in this repository

| Path | What it is |
|---|---|
| `lib/` | Flutter app (Android; a web build is used for demos with the simulator) |
| `firmware/cheesekeeper/` | ESP32 firmware (Arduino). `ck_core.*` is the portable protocol/security core |
| `firmware/host/` | Builds the same firmware core for Windows (`ck_sim.exe`) so tests run against the real device logic |
| `firmware/diagnostics/hw_check/` | Flash-first sketch that checks LED, button, crypto, RNG and Bluetooth on a new board |
| `local-chain/` | Local Ethereum test chain (Ganache) and a funding script |
| `test/` | Crypto vectors, protocol tests (firmware core and Dart simulator), end-to-end payment on a local chain |
| `docs/` | Protocol and security documentation |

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
   (e.g. *ESP32 Dev Module*) and port, and upload.

With `arduino-cli`:

```powershell
arduino-cli core install esp32:esp32
arduino-cli lib install ArduinoJson
arduino-cli compile --fqbn esp32:esp32:esp32 firmware/cheesekeeper
arduino-cli upload  --fqbn esp32:esp32:esp32 -p COM5 firmware/cheesekeeper
```

After boot the LED blinks briefly every 2 s: the CheeseKeeper is waiting for
the phone. LED codes, factory reset and troubleshooting:
[firmware/README.md](firmware/README.md).

### 2. Start a local test blockchain (for trying it without real money)

```powershell
cd local-chain
npm install
npm run chain
```

This starts Ganache on port 8545 (chain id 1337) with pre-funded test
accounts. For a physical phone, allow the port through the Windows firewall
once (admin PowerShell) and note the PC's Wi-Fi IP from `ipconfig`:

```powershell
New-NetFirewallRule -DisplayName "Ganache 8545" -Direction Inbound -Protocol TCP -LocalPort 8545 -Action Allow
```

Details: [local-chain/README.md](local-chain/README.md). You can also point
the app at any Ethereum JSON-RPC URL (e.g. a Sepolia testnet provider).

### 3. Install and use the app

Install the APK (`flutter build apk --release`, then
`build/app/outputs/flutter-apk/app-release.apk`) on an Android phone with
Bluetooth LE, or run `flutter run` with the phone connected.

1. **Set up:** *Get started* → *Find device* → pick `CheeseKeeper-XXXX` →
   create a new wallet (or restore a recovery phrase / import a key) → write
   down and confirm the 12 words → choose a password → **press BOOT** on the
   device when the app asks.
2. **Settings → Blockchain node:** enter `http://<PC IP>:8545` (the Android
   emulator uses `http://10.0.2.2:8545`) and tap *Save & test*.
3. **Wallet:** on a local chain, tap *Get 10 test ETH*.
4. **Send:** enter address, amount and password → review → **press BOOT** →
   the transaction is signed on the phone, broadcast, and the key is wiped
   from memory.

Debug builds also offer a **Simulated CheeseKeeper** (runs inside the app,
no hardware protection) for demos; release builds never show it.

## Development

Requirements: Flutter 3.24+ (Dart 3.5+; tested with Flutter 3.41), Android SDK, Node.js 18+ for the
local chain; Visual Studio 2019+ (C++) only for the firmware simulator.

```powershell
flutter pub get
flutter analyze
powershell -ExecutionPolicy Bypass -File firmware\host\build.ps1   # builds ck_sim.exe
flutter test                                                       # all tests
```

- `test/crypto_test.dart`: RFC 4231 HMAC, PBKDF2 and BIP39/BIP44 vectors, vault encryption.
- `test/device_protocol_test.dart`: the same 13 protocol/security tests against the
  real firmware core (`ck_sim.exe`) and the Dart simulator: one-time challenges,
  button requirement and timeout, lockout across reboots, self-erase, factory reset,
  malformed input.
- `test/chain_integration_test.dart`: creates a wallet, funds it, unlocks with
  password + button, signs, broadcasts and checks balances on the local chain
  (skipped when no chain is running).

A web build (`flutter build web`) runs the full UI against the simulator in a
browser; Bluetooth hardware needs the Android app.

## Status and limits

This is a hobby/educational hardware wallet, not an audited product. Read
[docs/SECURITY.md](docs/SECURITY.md) before trusting it with real funds; in
particular, enable ESP32 flash encryption for anything beyond testing.
