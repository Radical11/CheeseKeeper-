# CheeseKeeper firmware

Arduino firmware for the ESP32 hardware signer (protocol 3). The wallet's
private key is stored on the device, encrypted under a key that needs the
user's password and a random secret that never leaves the device. The phone
talks to it over an encrypted Bluetooth LE session that, once paired, only
that phone can open. The device decodes each unsigned transaction itself,
refuses anything but a plain ETH or ERC-20 transfer, prints what it is about
to sign, and signs (secp256k1) only after a password proof and a press of the
BOOT button. See [../docs/PROTOCOL.md](../docs/PROTOCOL.md).

**Upgrading from 2.x:** protocol 3 is not compatible with 2.x. After
flashing, the device counts as empty: set the wallet up again in the app
from your recovery phrase.

| File | Purpose |
|---|---|
| `cheesekeeper/cheesekeeper.ino` | ESP32 platform layer: BLE, NVS storage, LED, button |
| `cheesekeeper/ck_core.h/.cpp` | Portable protocol + security state machine (no ESP32 code) |
| `cheesekeeper/ck_eth.h/.cpp` | Keccak-256, strict RLP decoding and the signing policy (portable) |
| `cheesekeeper/ck_config.h` | Pins, limits, UUIDs |
| `host/` | Builds `ck_core` for Windows as `ck_sim.exe` (used by the app's tests) |
| `diagnostics/hw_check/` | Hardware check sketch for a new board |

## Requirements

- An ESP32 with Bluetooth LE: ESP32 (WROOM/WROVER DevKit), ESP32-S3 or ESP32-C3.
  ESP32-S2 has no Bluetooth.
- Arduino IDE 2.x or `arduino-cli`, with **esp32 by Espressif Systems 4.x**
  (it uses the new `BLE.h` API introduced in 4.0; core 3.x will not compile it).
- Library **ArduinoJson 7.x**.

**Partition scheme:** the firmware uses mbedTLS PSA crypto (P-256, AES-GCM,
secp256k1). The classic ESP32 build fills about 95 % of the default 1.25 MB
app partition, so use *Tools → Partition Scheme → Huge APP* (FQBN suffix
`:PartitionScheme=huge_app`) to leave headroom; ESP32-S3 and ESP32-C3 builds
fit the default comfortably. Huge APP drops OTA, which this firmware does not
use.

## Flashing

Arduino IDE: open `cheesekeeper/cheesekeeper.ino`, select the board
(*ESP32 Dev Module*, *ESP32S3 Dev Module* or *ESP32C3 Dev Module*) and the
port, and click Upload. If the upload hangs at "Connecting…", hold BOOT
until it starts.

arduino-cli:

```powershell
arduino-cli compile --fqbn esp32:esp32:esp32:PartitionScheme=huge_app firmware/cheesekeeper
arduino-cli upload  --fqbn esp32:esp32:esp32:PartitionScheme=huge_app -p COM5 firmware/cheesekeeper
arduino-cli monitor -p COM5 -c baudrate=115200
```

Serial output at boot:

```
=== CheeseKeeper firmware 3.0.0 ===
[ck] self-test ok; provisioned=no failures=0
[ck] device fingerprint E375-4D60-BD32-5038
[ck] advertising as CheeseKeeper-1A2B (ok)
```

The **device fingerprint** identifies this board's identity key. The app
shows the same value while pairing and in *Settings → Device*; if they
differ, something else answered the phone, so do not continue. A factory
reset creates a new identity (and prints the new fingerprint).

When the phone asks for a signature, the device prints its own reading of
the transaction before waiting for the button:

```
[ck] ================ SIGN REQUEST ================
[ck] Send 0.5 ETH to 0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed on Sepolia testnet (chain 11155111). Max fee 0.000063 ETH, nonce 4.
[ck] Press BOOT to sign, or wait 30 s to refuse.
```

With the board plugged into a computer you trust, this is an independent
check of what the phone asked for. The log never contains passwords, proofs
or secrets.

## Pins

| Function | ESP32 / ESP32-S3 | ESP32-C3 |
|---|---|---|
| Confirmation button | GPIO 0 (BOOT) | GPIO 9 (BOOT) |
| Status LED | GPIO 2 (ESP32), built-in RGB LED (S3) | built-in RGB LED |

Change them in `ck_config.h` if your board differs. A board without a user
LED works fine; you just lose the status display. To add one: GPIO 2 →
330 Ω → LED anode, LED cathode → GND.

## LED codes

| Pattern | Meaning |
|---|---|
| Short blink every 2 s | Advertising, waiting for the phone |
| Slow blink (0.5 s on / 0.5 s off) | Phone connected |
| **Fast blink** | **Waiting for you to press BOOT** (30 s) |
| Three quick flashes every 2 s | Locked out after wrong passwords; wait and retry |
| Steady on | BOOT is being held towards a factory reset |
| Rapid flicker | Self-test failed; the device refuses to operate |

## Button

- **Short press while the LED blinks fast:** approves the pending request:
  pairing (storing the wallet key), signing one payment, or erasing. A press
  at any other time does nothing. If the LED blinks fast and you did not just
  start one of those in the app, do not press.
- **Hold for 10 s:** factory reset: erases the wallet key, the device secret,
  the password check value and the failure counter, and creates a new
  identity key. LED stays on while held, then flashes 10 times. The wallet
  can then only be recovered with the recovery phrase (set up again and
  choose *Restore*).

## Security behaviour

- Everything except `info` and the `hello` handshake runs inside an
  encrypted session (P-256 ECDH with the device identity key and, once
  paired, the phone's pairing key; AES-256-GCM, sequence numbers). Tampered,
  replayed or reordered messages end it. Other phones cannot open one.
- The device signs only transactions it decodes itself: a plain ETH transfer
  or an ERC-20 `transfer`, with a chain id. It refuses bare hashes, token
  approvals, other contract calls, contract creation and malformed encodings.
- The private key is decrypted only inside `sign`, after the button press,
  and wiped right after signing. It is never sent back to the phone.
- Wrong passwords: after the 3rd, 4th, … 9th the device makes you wait 5 s,
  15 s, 30 s, 1 min, 5 min, 15 min, 1 h before the next try. The counter is
  written to flash *before* each check, so pulling the power does not reset
  it (a reboot restarts the current delay). The 10th wrong password erases the
  device. A correct password resets the counter.
- Every proof uses a fresh single-use challenge that expires after 60 s and
  is bound to its action (and, for signing, to the transaction).
- A button request times out after 30 s.
- At boot the device checks HMAC-SHA256 (RFC 4231), keccak-256, the hardware
  RNG, AES-GCM and ECDH; on failure it never advertises.
- Hardening for real funds (flash encryption, secure boot):
  see [../docs/SECURITY.md](../docs/SECURITY.md).

## Troubleshooting

| Problem | Try |
|---|---|
| Phone does not find the device | LED blinking every 2 s? Bluetooth and (Android ≤ 11) location on? Only one phone can be connected at a time; close nRF Connect or other apps |
| App says "not the CheeseKeeper your wallet is paired with" | The device was factory-reset (new identity) or another device answered. If you reset it, set the wallet up again from the recovery phrase |
| "Device is already paired" when setting up | It belongs to another wallet. Hold BOOT 10 s to erase it (only if you have that wallet's recovery phrase) |
| "Paired with another phone" | The device only talks to the phone it was set up with. New phone or reinstalled app: hold BOOT 10 s to erase it, then set up again from the recovery phrase |
| Device refuses to sign (`unsupported_tx`) | It signs only plain ETH and ERC-20 transfers. Contract interactions are refused on purpose |
| Compile error `BLE2902.h` / `BLEDevice.h` | You are on esp32 core 3.x or older; install 4.x |
| Compile error `ArduinoJson.h` | Install the ArduinoJson library |
| Rapid flicker after boot | Self-test failed; reflash, try another board |

## Running the core on a PC

`host/build.ps1` compiles `ck_core.cpp` with MSVC into `host/build/ck_sim.exe`
(HMAC, RNG, P-256, AES-GCM and secp256k1 from Windows CNG; secp256k1 needs
Windows 10 or later). Sign requests are printed on stderr. It speaks the same newline-delimited JSON on
stdin/stdout; lines starting with `!` simulate hardware (`!button`, `!hold`
(factory reset), `!reboot`, `!disconnect`, `!quit`). The Flutter tests run the
full protocol suite against it.

```powershell
powershell -ExecutionPolicy Bypass -File firmware\host\build.ps1
'{"id":1,"cmd":"info"}' | firmware\host\build\ck_sim.exe
```
