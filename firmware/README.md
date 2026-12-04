# CheeseKeeper firmware

Arduino firmware for the ESP32 hardware key. It stores a random 32-byte
device secret plus a password check value, and releases the secret over
Bluetooth LE only after a password proof and a press of the BOOT button.

| File | Purpose |
|---|---|
| `cheesekeeper/cheesekeeper.ino` | ESP32 platform layer: BLE, NVS storage, LED, button |
| `cheesekeeper/ck_core.h/.cpp` | Portable protocol + security state machine (no ESP32 code) |
| `cheesekeeper/ck_config.h` | Pins, limits, UUIDs |
| `host/` | Builds `ck_core` for Windows as `ck_sim.exe` (used by the app's tests) |
| `diagnostics/hw_check/` | Hardware check sketch for a new board |

## Requirements

- An ESP32 with Bluetooth LE: ESP32 (WROOM/WROVER DevKit), ESP32-S3 or ESP32-C3.
  ESP32-S2 has no Bluetooth.
- Arduino IDE 2.x or `arduino-cli`, with **esp32 by Espressif Systems 4.x**
  (it uses the new `BLE.h` API introduced in 4.0; core 3.x will not compile it).
- Library **ArduinoJson 7.x**.

Build sizes with core 4.0.0: ESP32 87 % of the default 1.25 MB app partition,
ESP32-S3 50 %, ESP32-C3 54 %. If a future core grows past the limit, pick
*Tools → Partition Scheme → Huge APP* (or add `:PartitionScheme=huge_app`
to the FQBN).

## Flashing

Arduino IDE: open `cheesekeeper/cheesekeeper.ino`, select the board
(*ESP32 Dev Module*, *ESP32S3 Dev Module* or *ESP32C3 Dev Module*) and the
port, and click Upload. If the upload hangs at "Connecting…", hold BOOT
until it starts.

arduino-cli:

```powershell
arduino-cli compile --fqbn esp32:esp32:esp32 firmware/cheesekeeper
arduino-cli upload  --fqbn esp32:esp32:esp32 -p COM5 firmware/cheesekeeper
arduino-cli monitor -p COM5 -c baudrate=115200
```

Serial output at boot:

```
=== CheeseKeeper firmware 1.0.0 ===
[ck] self-test ok; provisioned=no failures=0
[ck] advertising as CheeseKeeper-1A2B (ok)
```

The log never contains passwords, proofs or secrets, only command sizes and
events.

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

- **Short press while the LED blinks fast:** approves the pending request
  (pairing, unlocking for a payment or for showing the recovery phrase,
  erasing). A press at any other time does nothing.
- **Hold for 10 s:** factory reset: erases the device secret, the password
  check value and the failure counter. LED stays on while held, then flashes
  10 times. The wallet on the phone can then only be recovered with the
  recovery phrase (set up again and choose *Restore*).

## Security behaviour

- Wrong passwords: from the 3rd one on, the device makes you wait before
  the next try: 1 s, doubling up to 5 minutes. The counter is written to flash *before* each
  check, so pulling the power does not reset it. After 10 failures the device
  erases itself. A correct password resets the counter.
- Every proof uses a fresh single-use challenge that expires after 60 s.
- A button request times out after 30 s.
- At boot the device checks HMAC-SHA256 against RFC 4231 and sanity-checks the
  hardware RNG; on failure it never advertises.
- Hardening for real funds (flash encryption, secure boot):
  see [../docs/SECURITY.md](../docs/SECURITY.md).

## Troubleshooting

| Problem | Try |
|---|---|
| Phone does not find the device | LED blinking every 2 s? Bluetooth and (Android ≤ 11) location on? Only one phone can be connected at a time; close nRF Connect or other apps |
| "Device is already paired" when setting up | It belongs to another wallet. Hold BOOT 10 s to erase it (only if you have that wallet's recovery phrase) |
| Compile error `BLE2902.h` / `BLEDevice.h` | You are on esp32 core 3.x or older; install 4.x |
| Compile error `ArduinoJson.h` | Install the ArduinoJson library |
| Rapid flicker after boot | Self-test failed; reflash, try another board |

## Running the core on a PC

`host/build.ps1` compiles `ck_core.cpp` with MSVC into `host/build/ck_sim.exe`
(HMAC and RNG from Windows CNG). It speaks the same newline-delimited JSON on
stdin/stdout; lines starting with `!` simulate hardware (`!button`, `!hold`,
`!reboot`, `!disconnect`, `!quit`). The Flutter tests run the full protocol
suite against it.

```powershell
powershell -ExecutionPolicy Bypass -File firmware\host\build.ps1
'{"id":1,"cmd":"info"}' | firmware\host\build\ck_sim.exe
```
