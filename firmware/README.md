# CheeseKeeper firmware

Arduino firmware for the ESP32 hardware signer (firmware 4.2.0, protocol 4). With a
screen fitted, the device creates the wallet itself: it makes the BIP-39
recovery phrase, shows it only on its screen and derives the key (BIP-32
m/44'/60'/0'/0/0), so the phone never sees either. The wallet's
private key is stored on the device, encrypted under a key that needs the
user's password and a random secret that never leaves the device. The phone
talks to it over an encrypted Bluetooth LE session that, once paired, only
that phone can open. The device decodes each unsigned transaction itself,
refuses anything but a plain ETH or ERC-20 transfer, shows what it is about
to sign (on an optional OLED screen, and on the serial console), and signs
(secp256k1) only after a password proof and a press of the BOOT button. See
[../docs/PROTOCOL.md](../docs/PROTOCOL.md).

Firmware 4 also remembers whom it paid (encrypted list of 64 payees) and
marks each payment KNOWN, NEW PAYEE or LOOKALIKE (a lookalike needs BOOT
held for 5 s), can make first payments to new payees wait (cooling-off), and
keeps a hash-chained log of every signature that the app checks.

**Upgrading from 3.x:** flash 4.x over it; the wallet stays (no new setup).
The payee list starts empty, the signing log starts at #0 and cooling-off is
off. The app needs firmware 4.x. Wallets set up with 4.x also use the phone
key share. **From 2.x:** the device counts as empty: set the wallet up again
in the app from your recovery phrase.

| File | Purpose |
|---|---|
| `cheesekeeper/cheesekeeper.ino` | ESP32 platform layer: BLE, NVS storage, LED, button |
| `cheesekeeper/ck_core.h/.cpp` | Portable protocol + security state machine (no ESP32 code) |
| `cheesekeeper/ck_eth.h/.cpp` | Keccak-256, strict RLP decoding and the signing policy (portable) |
| `cheesekeeper/ck_ui.h/.cpp`, `ck_font.h` | What the screen shows: every screen drawn into a 128x64 frame (portable) |
| `cheesekeeper/ck_oled.h` | SSD1306 / SH1106 I2C driver (ESP32 only) |
| `cheesekeeper/ck_tftui.h/.cpp` | Colour-screen layout and the Keeper mascot, drawn pixel by pixel (portable) |
| `cheesekeeper/ck_tft.h` | ILI9341 SPI TFT driver (ESP32 only) |
| `cheesekeeper/ck_config.h` | Pins, limits, UUIDs |
| `host/` | Builds `ck_core` for Windows as `ck_sim.exe` (used by the app's tests); `screens_to_png.py` and `tft_to_png.py` turn its screen frames into pictures |
| `diagnostics/hw_check/` | Hardware check sketch for a new board |

## Requirements

- An ESP32 with Bluetooth LE: ESP32 (WROOM/WROVER DevKit), ESP32-S3 or ESP32-C3.
  ESP32-S2 has no Bluetooth.
- Arduino IDE 2.x or `arduino-cli`, with **esp32 by Espressif Systems 4.x**
  (it uses the new `BLE.h` API introduced in 4.0; core 3.x will not compile it).
- Library **ArduinoJson 7.x**.

**Partition scheme:** the firmware uses mbedTLS PSA crypto (P-256, AES-GCM,
secp256k1). The classic ESP32 build fills about 97 % of the default 1.25 MB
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
=== CheeseKeeper firmware 4.2.0 ===
[ck] colour screen enabled (ILI9341: SCK 18, MOSI 23, CS 5, DC 16, RST 17, LED 4)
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
[ck] Send 0.5 ETH to 0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed on Sepolia testnet (chain 11155111). Max fee 0.000063 ETH, nonce 4. [NEW PAYEE: never paid from this device]
[ck] Press BOOT to sign (hold it for a LOOKALIKE), or wait 30 s to refuse.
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

## Screen (optional, recommended)

A 128x64 monochrome OLED on I2C turns the device into a "what you see is what
you sign" wallet: before you press BOOT it shows, from its own decoding of
the transaction, the network, the amount, the **full** recipient address
(in groups of four characters) and, on a second page that alternates every
4 s, the maximum fee, the nonce and the token contract. A hacked phone can
lie on its own display but not on this one.

Any 0.96" SSD1306 or 1.3" SH1106 module works (4 pins, address 0x3C or 0x3D,
about 3 USD). Wire it to 3.3 V:

| OLED pin | ESP32 | ESP32-S3 | ESP32-C3 |
|---|---|---|---|
| VCC | 3V3 | 3V3 | 3V3 |
| GND | GND | GND | GND |
| SDA | GPIO 21 | GPIO 8 | GPIO 5 |
| SCL | GPIO 22 | GPIO 9 | GPIO 6 |

(The C3's usual I2C pins 8/9 are its LED and BOOT button, hence 5/6.) The
firmware finds the module at start-up and logs `[ck] screen found`; without
one it logs `[ck] no screen (optional)` and works as before. In
`ck_config.h`: `CK_OLED_SDA`/`CK_OLED_SCL` change the pins, `CK_OLED_SH1106 1`
fixes a picture shifted by two pixels with a noisy stripe on the right
(SH1106 module), `CK_OLED_ROTATE 1` turns it upside down, `CK_DISPLAY 0`
turns the feature off. The panel switches off after a minute with nothing to
show (OLEDs burn in) and wakes on any event or a short BOOT press.

![Every screen the device can show](../docs/screens.png)

What appears when:

| Screen | When |
|---|---|
| `READY` / `HELLO!` (not set up), device ID, Bluetooth name | Idle. The ID is the fingerprint the app shows |
| `PAIR WITH PHONE?` + device ID | The app asks to store a wallet key. Press BOOT only if the app shows the same ID |
| `SIGN? <network>`: amount, full address, then fee and nonce | A payment to a payee this device paid before waits for BOOT; countdown top right |
| `NEW PAYEE <network>`: amount and address, `NEW PAYEE` page, then fee and nonce | First payment to this address from this device: check every group |
| `LOOKALIKE!`: warning, new and old address one above the other, amount, details; `HOLD 3s` while held | The address starts and ends like one you paid but is different (address poisoning). Signs only if BOOT is **held** 5 s |
| `CHANGE RULE?` `OFF → 1h` | The app asks to change the cooling-off delay |
| `ERASE WALLET?` | The app asks for an erase (password checked already) |
| `SIGNED` (with `Signature #N` and the log head), `PAIRED`, `ERASED`, `REFUSED`, `DENIED`, `TIMED OUT`, `CANCELLED`, `WAIT`, `CHANGED` | Outcome of the last request, for 5 s. `REFUSED` = not a plain transfer; `DENIED` = wrong password, with the tries left; `WAIT` = cooling-off, send it again later |
| Idle: `#N log XXXXXXXX`, `Cooling off: N min` | Signatures so far and the log head (the app shows the same); a payment waiting out cooling-off |
| `LOCKED` | Lockout after wrong passwords, with the time left |
| `ERASE 7s` | You are holding BOOT towards a factory reset; let go to cancel |
| `FAULT` | Self-test failed; do not use the device |

An unknown ERC-20 token is shown as `UNKNOWN TOKEN` with its raw amount (the
device cannot know its decimals or trust its symbol); USDC, USDT, DAI on
mainnet and USDC on Sepolia are shown with their real symbol and decimals.

### Colour screen (2.4" / 2.8" ILI9341 TFT)

The common red 240x320 SPI module (with touch and SD pads) works instead of
the OLED. It shows the same screens, twice the size, in the app's colours,
with the Keeper (the app's cheese mascot) peeking over the top. The Keeper
dozes until the phone connects, watches a payment while it waits for BOOT,
looks alarmed and turns the screen red for a lookalike address, a refusal
or a wrong password, and cheers in green when a signature goes out.

| Display pin | ESP32 DevKit |
|---|---|
| VCC | VIN (5 V) |
| GND | GND |
| CS | D5 (GPIO 5) |
| RESET | TX2 (GPIO 17) |
| DC | RX2 (GPIO 16) |
| SDI (MOSI) | D23 |
| SCK | D18 |
| LED | D4 (backlight) |
| SDO (MISO) | not connected |
| T_CLK | D32 (touch, optional) |
| T_CS | D33 (touch) |
| T_DIN | D25 (touch) |
| T_DO | D26 (touch) |
| T_IRQ | D27 (touch) |
| SD_* (second header) | not connected |

Without MISO the firmware cannot detect the module, so it is switched on in
`ck_config.h` (`CK_TFT`, on by default for the classic ESP32): set it to 0 on
a board without one, or the device reports a screen it does not have. An
OLED found on I2C takes precedence. `CK_TFT_ROTATION 3` turns the picture
upside down, `CK_TFT_INVERT 1` fixes inverted colours, `CK_TFT_SPI_HZ` sets
the clock (20 MHz suits breadboard wires). The backlight goes off after five
minutes with nothing to show.

![The colour screen](../docs/screens-tft.png)

`ck_sim --render-samples DIR` also writes the colour version of every screen
to `DIR/tft/` (with touch buttons) and `DIR/tft-boot/` (without);
`python host/tft_to_png.py DIR/tft sheet.png` makes a sheet.

#### Touch (optional)

The module's touch panel turns the sides of the screen into big buttons:
**NO** on the left, **OK / SIGN / PAIR / ERASE / DONE / NEXT** on the right,
next to the Keeper. It needs five more wires, in the module's order, to five
pins in a row on the DevKit's left header (no other wire changes):

![Touch wiring](../docs/touch-wiring.svg)

On the first start with the wires in place the screen says **TOUCH SETUP**:
tap the middle of each of the three crosses, then the fourth one that checks
the result. The calibration is kept in its own storage, so a factory reset
does not ask again. To redo it, keep a finger on the screen while plugging
the USB cable in. If nobody taps, touch stays off (BOOT works as before) and
the device does not ask again until you do that. The serial console says
`touch panel found` or `no touch panel answered`.

What a touch can and cannot do:

- A tap counts when the finger comes up **inside the same button** it went
  down on, and only once the request has been on the screen for a second
  (`CK_TOUCH_ARM_MS`): a finger resting on the glass cannot answer a request
  it has not seen.
- **NO** refuses the request at once (the app says "You said no on the
  CheeseKeeper"); waiting still says no too.
- A lookalike payee or a high fee shows **HOLD**: keep a finger on it for
  5 s, as with BOOT. Lifting it or sliding off stops.
- Tapping the payment's text turns to its next page.
- Creating a wallet: swipe left or right through the 12 words (or tap
  NEXT), and answer the backup quiz by tapping the right word on the
  screen: the phone learns nothing about the answers.
- On the home screen the Keeper plays: its eyes follow your finger, a poke
  makes it hop and giggle, three quick pokes tickle it, stroking it back and
  forth makes it purr, and a finger held still on it is a hug (hearts and a
  blush). After some play it asks for cheese: a crumb pops up beside it now
  and then; tap it before it goes to feed it. Tap anywhere else to make the
  device visible to the phone (like a short BOOT press). Play never answers
  a request: during one the Keeper only watches.
- The factory reset stays on the BOOT button only.

`CK_TOUCH 0` in `ck_config.h` switches touch off; the pins are
`CK_TOUCH_CLK` ... `CK_TOUCH_IRQ` (`CK_TOUCH_IRQ -1` if T_IRQ is not wired:
the panel is then polled every 15 ms). The touch chip is read on its own
pins, bit-banged, so it never shares the display's SPI bus.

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
  pairing (storing the wallet key), signing one payment, changing the
  cooling-off rule, or erasing. A press at any other time does nothing. If
  the LED blinks fast and you did not just start one of those in the app, do
  not press.
- **Short press while the screen shows `WORDS 1-3/12` (creating a
  wallet):** shows the next three words; after word 12 the quiz
  (`WORD #n ?`, then tap the letter in the app), and from the quiz back to
  word 1.
- **Hold for 5 s while the screen says `LOOKALIKE!` or `HIGH FEE!`:** signs
  a payment to an address that imitates one you paid, or one with a fee far
  above normal (over 0.01 ETH). Letting go early does not sign.
- **Short press while the screen shows `RECEIVE ADDRESS`:** puts it away.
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
- A button request times out after 30 s (not while BOOT is held for a
  lookalike).
- Recipients are compared with the device's own encrypted payee list (new /
  known / lookalike); the list is extended only after a signature.
- Cooling-off (off by default): the first payment to a new payee waits the
  chosen delay; shortening the delay waits too. Pending waits live in RAM.
- Signing log: `head = keccak256("ck-log-v4" ‖ head ‖ n ‖ hash)` is written
  to flash before each signature is released.
- Creating a wallet (`generate`): 128 bits from the hardware RNG (the
  phone's optional 32 bytes are HMAC-mixed in and cannot steer it), BIP-39
  words, PBKDF2-HMAC-SHA512 seed, BIP-32 key; about 2.2 s on an ESP32. The
  words are drawn only on the screen, never sent or printed. Two quiz answers
  (letters) and a BOOT press store the wallet; a dropped link, a new session,
  `cancel` or 10 minutes idle forget it (it is in RAM only).
- At boot the device checks HMAC-SHA256 (RFC 4231), keccak-256, SHA-256,
  SHA-512 (one and two blocks), RIPEMD-160, HMAC-SHA512 and PBKDF2-SHA512
  against full published digests, BIP-32 test vector 1 (master key and the
  hardened child m/0'), the BIP-39 checksum, the hardware RNG, AES-GCM and
  ECDH; on failure it never advertises.
- Hardening for real funds (flash encryption, secure boot):
  see [../docs/SECURITY.md](../docs/SECURITY.md).

## Pairing over the USB cable, Bluetooth after

The device is paired over its USB cable only (firmware 4.3.1): until it is
set up its radio stays off, it refuses Bluetooth connections, and the core
answers `provision`, `generate` and `finish` with `cable_only` on any other
link. Nobody in radio range can watch or meddle with the first key
exchange. The Android app has its own USB driver for the boards' chips
(CP210x, CH340, CDC-ACM: `android/.../UsbSerial.kt`, through an OTG
adapter); the web app uses Web Serial (Chrome or Edge on a computer).

Once paired, the app talks to it over Bluetooth only. The protocol on the
cable is the same sealed, paired one as over the radio (see
[PROTOCOL.md](../docs/PROTOCOL.md#usb-cable-firmware-43)); the serial
console keeps printing its `[ck]` lines, which the app skips. While the
cable link is up the device does not advertise, and a phone connected over
Bluetooth gets priority (the cable gets `busy`). Close the Arduino serial
monitor first: only one program can open the port. A wipe or a factory
reset turns the radio off again until the device is paired anew.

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
| Screen stays dark | Log says `no screen`? Check 3V3/GND/SDA/SCL and the pins in `ck_config.h`. Log says `screen found` but nothing shows: it may be asleep (press BOOT briefly) |
| Picture shifted, noisy stripe on the right | 1.3" SH1106 module: set `CK_OLED_SH1106 1` |
| "That port is busy" (USB cable) | Another program has the port open: close the Arduino serial monitor, PuTTY, or a second browser tab |
| "No CheeseKeeper answered on that port" | Wrong port (unplug the board: the right one disappears from the list), or firmware older than 4.3 |
| Touch taps land in the wrong place | Hold a finger on the screen while powering on to calibrate again |

## Running the core on a PC

`host/build.ps1` compiles `ck_core.cpp` with MSVC into `host/build/ck_sim.exe`
(HMAC, RNG, P-256, AES-GCM and secp256k1 from Windows CNG; secp256k1 needs
Windows 10 or later). Sign requests are printed on stderr. `--hold-ms MS`
sets the lookalike hold time and `--cool-unit MS` the length of one
cooling-off "minute" (both for tests). With
`--screen-dir DIR` it acts as if a screen is fitted and writes every frame
it would draw to `DIR` (images plus their text in `screens.txt`);
`--render-samples DIR` draws one example of each screen. It speaks the same newline-delimited JSON on
stdin/stdout; lines starting with `!` simulate hardware (`!button` press and
release, `!press` / `!release` to hold it, `!hold` (factory reset),
`!reboot`, `!disconnect`, `!quit`). The Flutter tests run the
full protocol suite against it.

```powershell
powershell -ExecutionPolicy Bypass -File firmware\host\build.ps1
'{"id":1,"cmd":"info"}' | firmware\host\build\ck_sim.exe
firmware\host\build\ck_sim.exe --render-samples screens
python firmware\host\screens_to_png.py screens docs\screens.png
```

### Fuzzing

`host/fuzz.ps1` builds the core with AddressSanitizer into
`host/build/fuzz/fuzz.exe` (`host/fuzz.cpp`) and runs three fuzzers:

- **protocol:** a phone that opens real encrypted sessions and sends random
  valid and hostile requests (wrong and replayed proofs, mutated
  transactions, broken frames, odd JSON), presses, holds and releases the
  button, jumps the clock (across the 32-bit wrap), reboots, and with
  `fail` makes random flash writes fail. After every step it checks the
  device against its own model of the rules: a signature only after the
  right password and a press made after the request, a lookalike only after
  a full hold, a new payee only after its cooling-off, a weaker rule only
  after the wait, payee verdicts, the log hash chain, the lockout, and no
  answer to a sealed request ever sent in clear;
- **wallet creation** (`fuzz seed`, a tenth of the steps): the same with a
  screen, so the device also creates wallets itself, mostly walked through
  the way a user does (pages, quiz, finish) with every other request mixed
  in. It checks that no two consecutive words of the phrase and not the key
  appear in any output, that an answer counts only if it is the right letter
  for the current question while the quiz is on the screen, that a wrong one
  goes back to word 1, that the stored key and account key are those of the
  words shown, that nothing is stored before the check and a press, that a
  setup never outlives its timeout and that an ended setup leaves nothing in
  RAM. The created wallets then sign, change rules and get wiped like any
  other;
- **transactions:** mutated and generated transactions through the RLP
  parser; `flutter test test/tx_differential_test.dart` then checks that
  the app decodes every one exactly like the device.

```powershell
powershell -ExecutionPolicy Bypass -File firmware\host\fuzz.ps1 -Steps 30000 -Seeds '1,2,3'
```

A failed check prints the seed and step to replay. Planted bugs (a short
press signing a lookalike, half the cooling-off, weakening without the wait,
a wrong log counter, a 19-byte payee match, a request outliving its session,
a reusable challenge, an answer accepted while the words are showing, the
phrase added to a reply) are each caught within seconds.
