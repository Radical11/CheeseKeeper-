# CheeseKeeper device protocol (version 4)

The app and the ESP32 exchange newline-terminated JSON objects over one
Bluetooth LE GATT service. The same protocol runs over stdin/stdout in the
PC build of the firmware core (`firmware/host`), which is how the tests
exercise it. The in-app simulator (`lib/core/device/simulated_device.dart`)
implements it too.

In one paragraph: the phone opens an encrypted, mutually authenticated session
with `hello`. Inside it, either the device creates the wallet itself and shows
its recovery phrase only on its own screen (`generate`, `confirm`, `finish`,
firmware 4.2), or the phone hands over a private key it made or restored
(`provision`). Either way the phone gives its pairing public key; the device stores the
wallet key encrypted under a key that needs both the password and a
device-only secret, and from then on opens sessions only for that phone. The
key never leaves the device. Each payment is a `sign` request carrying a
password proof and the full unsigned transaction: the device hashes and
decodes it itself, refuses anything but a plain ETH or ERC-20 transfer,
prints what it is about to sign, and signs (secp256k1) only after its BOOT
button is pressed.

Version 4 adds four protections on top: the device remembers whom it paid
and flags new and lookalike recipients itself; it can hold back first
payments to new recipients (cooling-off); it keeps a hash-chained log of
everything it signed; and the password keys can include a secret held in the
phone's secure hardware.

Firmware 4.2 (same protocol number, announced by `seedgen` in `hello` and
`info`) lets a device with a screen create the wallet: the phone never sees
the recovery phrase or the key. See [Wallet created on the device](#wallet-created-on-the-device).

## What changed from version 3

| | Version 3 | Version 4 |
|---|---|---|
| Recipients | every payment looks the same | the device keeps an encrypted list of addresses it paid and marks each payment `known`, `new` or `lookalike`; a lookalike needs the button **held** (5 s) |
| Cooling-off | – | `policy` sets a delay (0 to 24 h) for first payments to new recipients; weakening it waits out the current delay |
| Signing log | – | each signature extends a keccak hash chain before it is released; `info` and `sign` report `{n, head}` |
| Password keys | from the password | from the password and, optionally, a key in the phone's secure hardware (`share`) |
| Firmware | 3.x | 4.x (keeps a 3.x device's wallet: no new setup needed) |

A 4.x device works with a version 3 wallet record: there is no phone share,
the payee list starts empty and the log starts from the wallet key. The app
refuses firmware 3.x (`old_firmware`).

## What changed from version 2

| | Version 2 | Version 3 |
|---|---|---|
| Who can open a session | any phone in radio range | before pairing: anyone; after pairing: only the phone holding the pairing key |
| What the device signs | any 32-byte hash the phone sends | only an unsigned transaction it decodes itself: an ETH transfer or an ERC-20 `transfer` with a chain id |
| What the device reports | `r ‖ s` | `r ‖ s` plus its own reading of the transaction, which the app compares with what the user asked to send |
| Labels | `ck-…-v2` | `ck-…-v3` |

Versions 2 and 3 do not talk to each other (`old_firmware`). A 3.x device
with a 2.x record counts as empty and is set up again from the recovery phrase.

## Transport

| | UUID | Properties |
|---|---|---|
| Service | `4fafc201-1fb5-459e-8fcc-c5c9c331914b` | advertised |
| Command (phone → device) | `beb5483e-36e1-4688-b7f5-ea07361b26a8` | Write, Write without response |
| Response (device → phone) | `beb5483f-36e1-4688-b7f5-ea07361b26a8` | Notify |

- Advertised name `CheeseKeeper-XXXX` (last two bytes of the BT MAC). The app
  scans by service UUID, not by name.
- The phone requests MTU 247. Each message is UTF-8 JSON followed by `\n`,
  split into chunks of at most MTU − 3 bytes in both directions; the receiver
  joins chunks until the newline. The device also accepts a line with no
  newline after 300 ms of silence.
- Request lines are at most 2304 bytes (a sealed `sign` with the largest
  accepted transaction is about 2 KB); decrypted requests at most 1024;
  response lines at most 2 KB. Unsigned transactions are at most 400 bytes.
- One phone at a time. A new connection, or a disconnect, ends the session
  and cancels any pending request.

### USB cable (firmware 4.3+)

The same lines also travel over the board's USB serial port (115200 baud,
8N1), for a computer without Bluetooth: the web app uses Web Serial (Chrome
or Edge). The port also carries the device's log lines (`[ck] ...`) and,
after a reset, the boot ROM's text, so **only lines that start with `{` are
protocol lines**; everything else is skipped. Lines end in `\n` (a `\r`
before it is ignored).

- The link starts with the first `{` line, if no phone is connected over
  Bluetooth (otherwise the answer is `{"link":"busy"}`). While it lasts the
  device does not advertise. It ends after 60 s without a line, or on
  `{"link":"close"}`; either way the session ends as on a Bluetooth
  disconnect.
- Two link lines never reach the protocol: `{"link":"ping"}`, answered
  `{"link":"pong"}`, is the app's keepalive (every 20 s) and its check that
  a CheeseKeeper is on the port; and `{"link":"close"}`.
- Everything else is exactly as over Bluetooth: the `hello` handshake, the
  pinned identity key, the pairing key and sealed messages. The cable is no
  more trusted than the radio.
- On a DevKit, the USB chip's RTS line resets the ESP32 and DTR selects
  download mode. The web app sets both on after opening the port, the
  Android app leaves them off (CDC devices: both on); neither combination
  resets the board. The app pings for up to 12 s, so a board that did reset
  on open has time to boot.
- **Pairing happens here only** (firmware 4.3.1): `provision`, `generate`
  and `finish` on any other link answer `cable_only`, and a device that is
  not set up does not advertise or accept Bluetooth connections. Once
  paired, the app uses Bluetooth only.

## Plaintext and sealed messages

Only two commands work in plaintext: `info` and `hello`. Everything else must
be *sealed* inside the session that `hello` opens, or the device answers
`need_session`.

A sealed message, in either direction, is

```json
{"s": 0, "c": "<hex(AES-256-GCM ciphertext || 16-byte tag)>"}
```

where `s` is that direction's sequence number (0, 1, 2, …) and the plaintext
is an ordinary request or response object. A gap, replay, reorder or failed
tag closes the session (`bad_session`) and cancels a request still waiting
for the button: it is never completed, or answered in clear, outside the
session it came from (firmware 4.0.1). The phone must `hello` again. While a
session is open the phone ignores plaintext lines other than `bad_session` /
`need_session`, so nothing injected on the radio link passes for an answer.

## Session handshake (`hello`)

```
→ {"id":1,"cmd":"hello","epk":"<phone ephemeral P-256 public key, 65 bytes hex>"}
← {"id":1,"ok":true,"proto":3,"fw":"3.1.0","provisioned":true,"paired":true,
   "display":true,"epk":"<device ephemeral key>","idk":"<device identity key>","conf":"<hex(32)>"}
```

`display` (also in `info`) says the device has its own screen; the app then
tells the user to check the request there. `touch` (firmware 4.3+, sent only
when true) says that screen is a touch screen with NO / OK buttons beside
BOOT. Both are informational only: nothing in the protocol depends on them.

Both sides compute (`‖` is concatenation, labels are ASCII, MACs are
HMAC-SHA256):

```
z1   = ECDH(phone ephemeral, device ephemeral)        x-coordinate, 32 bytes
z2   = ECDH(phone ephemeral, device identity)
z3   = ECDH(phone pairing key, device ephemeral)      only when "paired" is true
th   = HMAC("ck-hello-v3", epk_phone ‖ epk_device ‖ idk [‖ phone pairing public key])
okm  = HKDF-SHA256(salt th, ikm z1 ‖ z2 [‖ z3], info "ck-session-v3", 96 bytes)
k_pd = okm[0..32]     phone → device key
k_dp = okm[32..64]    device → phone key
conf = HMAC(okm[64..96], "ck-confirm-v3")
nonce(dir, seq) = dir(4 bytes: "ckpd" or "ckdp") ‖ 0x00000000 ‖ seq (uint32 big-endian)
AAD  = "ck-msg-v3"
```

- `z2`: only the holder of the device's identity private key can derive the
  session keys, and the phone checks `conf` before sending anything.
- `z3`: once the device is paired, only the holder of the phone's pairing
  private key can derive them either. Anyone else's first sealed message fails
  to decrypt and ends the session, so a stranger in radio range cannot reach
  the password check at all: no guessing, and no way to run the device into
  its self-wipe. The device cannot tell which phone is knocking, so it says
  nothing more; the app reports `not_paired` when `conf` fails on a device
  whose identity it trusts.
- A phone without a pairing key (for example during setup, to show that a
  device is already in use) still gets the `hello` reply and can use plaintext
  `info`, but no session.

The pattern is close to Noise `KK` with a trust-on-first-use start: both
static keys are learned at pairing, both ephemeral keys are fresh per
connection, and the transcript is bound into the key schedule.

**Identity pinning.** The device creates its P-256 identity key on first boot
(and again after every factory reset). The phone stores `idk` at pairing and,
on every later connection, refuses a device whose `idk` differs
(`wrong_device`). The pairing screen and the device's serial console both show
the fingerprint `SHA-256(idk)[0..8]` as `XXXX-XXXX-XXXX-XXXX`, so the user can
check that the phone is talking to their device rather than an impostor.

## Password keys

On the phone:

```
P = PBKDF2-HMAC-SHA256(password, salt 16 random bytes, 600 000 iterations, 32 bytes)
A = HMAC(P, "ck-auth-v3")       proves the password to the device
U = HMAC(P, "ck-unwrap-v3")     lets the device open the wallet key
```

With a phone key share (version 4, the default for new wallets) `P` is first
mixed with a key `K` that the phone keeps in its secure hardware (Android
Keystore: StrongBox, else TEE; `lib/core/crypto/phone_share.dart`):

```
q  = HMAC-SHA256(K, HMAC(P, "ck-share-in-v4"))   computed inside the keystore
P' = HMAC(P, "ck-share-v4" ‖ q)
A  = HMAC(P', "ck-auth-v3"),  U = HMAC(P', "ck-unwrap-v3")
```

`K` cannot be exported, so the password is useless without this phone, and
copied app data cannot be used to test passwords offline. The device cannot
tell the difference; `provision` tells it whether a share is in use
(`share`: `hardware`, `software` or `none`) and `info` reports it back. Where
no keystore is available (web, desktop) the app uses a random key kept with
its data (`software`). The recovery phrase does not depend on `K`: a lost
phone means restoring onto a new phone and device.

`A` and `U` are wiped from memory after each request.

## Commands

Every request has a `cmd` and an integer `id`, echoed in the response.

| Command | Request fields | Button | Success response |
|---|---|---|---|
| `info` | – | no | status (below); plaintext or sealed |
| `hello` | `epk` | no | handshake (above); plaintext |
| `provision` | `auth` = A, `unwrap` = U, `key` = wallet private key (32 bytes), `pub` = its secp256k1 public key (65 bytes), `phone` = the phone's P-256 pairing public key (65 bytes), `share` = `hardware` / `software` / `none` (optional) | yes | `pub` |
| `generate` | `auth`, `unwrap`, `phone`, `share` as for `provision`; `entropy` = 32 bytes from the phone (optional) | no | `words` 12, `pages` 4, `checks` 3, `choices` 3 |
| `confirm` | `q` = question number (1, 2), `pick` = 0 for A, 1 for B, 2 for C | no | `done`, `next` |
| `finish` | – | yes | `pub`, `account` {`pub`, `cc`, `pfp`, `mfp`}, `seed`: `device` |
| `challenge` | – | no | `nonce`: hex(16) |
| `verify` | `proof` | no | `{"ok":true}` (login) |
| `sign` | `proof`, `unwrap` = U, `tx` = the unsigned transaction (hex, ≤ 400 bytes) | yes (held for a lookalike) | `sig`: hex(64) = r ‖ s, `tx`: the device's reading (below), `payee`, `log` |
| `policy` | `proof`, `coolMin` (0 to 1440) | yes | `coolMin` now in force |
| `wipe` | `proof` | yes | `wiped: true` |
| `cancel` | – | no | `{"ok":true}`; the pending request gets `cancelled` |

```json
→ {"id":7,"cmd":"info"}
← {"id":7,"ok":true,"fw":"4.2.0","proto":4,"provisioned":true,"paired":true,"failures":0,
   "maxFailures":10,"lockedMs":0,"button":true,"pending":false,"session":true,"display":true,
   "seedgen":true,"coolMin":60,"share":"hardware","seed":"device","log":{"n":37,"head":"9f2c1a3b…"},
   "cooling":[{"to":"0x5aae…beaed","readyMs":2460000}]}
```

`seedgen` (firmware 4.2+) says the device can create the wallet itself (it
has a screen). `coolMin`, `share`, `seed` (where the recovery phrase was
made: `device` or `phone`), `log` and `cooling` are only sent inside the
session, by a provisioned device. While a wallet is being created, a sealed
`info` also carries `setup`: `words` (phrase on screen), `check` (quiz) or
`checked`. `cooling` lists recipients waiting out the cooling-off
delay (`readyMs` 0: send again now) and a pending weaker policy (`coolMin`
instead of `to`).

### provision

Only on an empty device. The device checks that `key` really belongs to
`pub` and that `phone` is a valid P-256 point, waits for the button, then:

```
S       = 32 random bytes                           (device secret)
K       = HMAC(U, "ck-wrap-v3" ‖ S)
wrapped = iv(12 random) ‖ AES-256-GCM(K, iv, aad "ck-wkey-v3" ‖ pub, key)
stores  A, S, wrapped, pub, phone, share;  forgets U and key
log     = (0, keccak256("ck-log-v4" ‖ pub));  cooling-off off;  payee list empty
```

The phone then wipes its copy of the private key. It keeps only the
*wallet record* (`lib/core/crypto/ck_crypto.dart`, `WalletRecord`): address,
public key, salt, iteration count, device id, pinned identity key and its own
pairing key. The record holds no wallet secret; the pairing key only lets this
phone open sessions.

### Wallet created on the device

Firmware 4.2 with a screen. The recovery phrase never leaves the device: not
over Bluetooth, not on the serial console. The phone only learns the public
key and the public account key.

1. `generate` (only on an empty device; `no_display` without a screen). The
   device draws 32 bytes from its hardware generator and mixes in the
   phone's optional `entropy`:

   ```
   E      = first 16 bytes of HMAC(device random 32, "ck-seed-v4" ‖ phone entropy)
   phrase = BIP-39(E)                                  (12 English words)
   seed   = PBKDF2-HMAC-SHA512(phrase, "mnemonic", 2048)
   key    = BIP-32 m/44'/60'/0'/0/0;  account key = m/44'/60'/0' (public part)
   ```

   Keyed by the device's own draw, the phone's bytes cannot make `E`
   predictable; they only help if the device's generator were weak. It takes
   about 2.2 s on an ESP32 (PBKDF2 0.7 s, BIP-32 1.5 s). The device also picks
   two word positions to ask about. All of this is in RAM only.
2. The screen shows the words three at a time (`WORDS 1-3/12`); each BOOT
   press shows the next three. After word 12 it asks `WORD #n ?` with three
   candidates, A, B and C, the right one at a random place. From the question
   BOOT goes back to word 1.
3. `confirm {q, pick}`: the phone sends only the letter the user tapped. It
   is accepted only while the question is on the screen (`not_shown`
   otherwise) and only for the current question (`stale`). A wrong letter
   answers `wrong_word`, sends the screen back to the words (the first
   press clears the "WRONG" message) and starts the quiz over: three new
   positions, new candidates, question 1 again (firmware 4.3.1; before, the
   same question came back and could be guessed until it passed). The third
   wrong answer answers `backup_failed` and throws the phrase away: nothing
   was stored, and `generate` starts again with new words. After three right
   answers in a row, `done: true`.
4. `finish` (`not_checked` before that): the usual pairing prompt and BOOT
   press, then the device stores everything exactly as `provision` does and
   answers `pub`, `account` and `seed: "device"`. The app checks that the
   account key leads to `pub`.

The setup is dropped, and nothing is stored, when the link drops, a new
`hello` arrives, `cancel` is sent with nothing pending, the device is reset,
or ten minutes pass without a button press or answer (`setup_expired` on the
screen). `provision` answers `busy` while a setup runs.

### Proofs

`verify`, `sign` and `wipe` each need a fresh `challenge` (single-use, valid
60 s). The proof is

```
proof = HMAC(A, label ‖ nonce ‖ extra)
  verify: label "ck-verify-v3", extra empty
  sign:   label "ck-sign-v3",   extra = keccak256(tx), computed by each side itself
  wipe:   label "ck-wipe-v3",   extra empty
  policy: label "ck-policy-v4", extra = coolMin as 32-bit big-endian
```

so a proof cannot be reused for another action or another transaction.

The device consumes the challenge, **records the attempt as a failure in
flash before checking it**, compares in constant time and clears the counter
only on success. For `sign` it also opens `wrapped` with `U` before asking
for the button; a correct proof with a wrong `U` also counts as a failure.

### sign: what the device accepts

`tx` is exactly what gets hashed and signed: `0x02 ‖ rlp([chainId, nonce,
maxPriorityFeePerGas, maxFeePerGas, gasLimit, to, value, data, accessList])`
for EIP-1559, or `rlp([nonce, gasPrice, gasLimit, to, value, data, chainId, 0,
0])` for legacy EIP-155. Before anything else the device decodes it with a
strict RLP parser (`firmware/cheesekeeper/ck_eth.cpp`; the app's copy is
`lib/core/chain/tx_policy.dart`) and refuses:

| Refused | Code |
|---|---|
| Malformed or non-canonical RLP (leading zeros, long form for short data, trailing bytes, integers over 256 bits) | `bad_tx` |
| Other transaction types (EIP-2930, blob, set-code, …) | `unsupported_tx` |
| Legacy without an EIP-155 chain id (replayable on every chain), or chain id 0 | `unsupported_tx` |
| Contract creation (`to` empty) | `unsupported_tx` |
| A non-empty access list | `unsupported_tx` |
| Any `data` other than nothing (ETH transfer) or exactly ERC-20 `transfer(address,uint256)` with no ETH attached | `unsupported_tx` |
| A fee `gasLimit × maxFeePerGas` that does not fit in 256 bits | `unsupported_tx` |

So the device never signs a bare hash, a token approval, a permit, a swap or
any other contract call: the usual ways a compromised phone or a malicious
dapp drains a wallet. A refusal is not a password failure and does not touch
the counter.

If the transaction passes, the device computes `keccak256(tx)` itself, checks
the proof against it, shows its reading on its screen (network, amount, full
recipient address; then maximum fee, nonce and token contract) and prints it
on the serial console (for example `Send 0.5 ETH to 0xAb…Cd on Sepolia testnet
(chain 11155111). Max fee 0.000063 ETH, nonce 4.`), and asks for the
button. Both the `pending` reply and the final reply carry its reading:

```json
"tx": {"type":2,"chain":"11155111","nonce":"4","to":"0x…","token":false,
       "recipient":"0x…","amount":"500000000000000000","fee":"63000000000000"}
```

(`to` is the transaction target, i.e. the token contract for ERC-20;
`recipient` receives the funds; `amount` is in wei or token base units; `fee`
is the maximum network fee in wei.)

After the press the device decrypts the wallet key, signs the hash with ECDSA
on secp256k1 (the ESP32 uses RFC 6979 deterministic nonces through mbedTLS
PSA; the PC build uses Windows CNG), wipes the key and returns `r ‖ s` and
`tx`. The app:

1. decodes the same bytes with its own copy of the parser and refuses to
   continue if the device's reading differs (`device_mismatch`);
2. normalises `s` to the low half of the curve order (EIP-2) and finds the
   recovery id by recovering the public key and comparing it with the record;
3. assembles the signed transaction (legacy EIP-155 or EIP-1559 type 2) and
   checks the hash the node reports.

It never broadcasts a signature that does not recover to the wallet address.

### Payees and lookalikes

The device keeps the last 64 addresses it paid, encrypted (AES-256-GCM) under
`HMAC(U, "ck-payees-v4" ‖ S)`: only a request with the right password can
read or extend the list, and a stolen device does not reveal whom you pay.
Each `sign` compares `recipient` (the token receiver for ERC-20) with it:

| `payee` | When | Device |
|---|---|---|
| `known` | paid before from this device | "SIGN? <network>", two pages |
| `new` | never paid | "NEW PAYEE <network>", plus a page asking to check every group |
| `lookalike` | not paid before, but its first and last hex digits match one that was: at least 3 + 3, or 8 together (`lookalikeScore`) | "LOOKALIKE!", a warning, both addresses one above the other; the button must be **held** for 5 s, a short press does nothing |

Lookalikes are how address poisoning works: the attacker sends dust from an
address that starts and ends like one you use, hoping you copy it from your
history. The recipient joins the list only after it was signed.

### Cooling-off (`policy`)

With `coolMin` > 0, the first payment to a `new` or `lookalike` recipient is
not signed at once:

```json
← {"id":14,"ok":false,"err":"cooling_off","retryMs":3600000,"coolMin":60,"payee":"new"}
```

The first such request starts the clock (up to 4 recipients at a time, in
RAM: a reboot forgets them, which only restarts the wait). The same recipient
sent again after the delay, within the following hour, goes to the button as
usual. Known payees are never delayed. `cooling_off` is not a password
failure.

`policy` changes the delay with the password and a button press. A longer
delay takes effect at once. A shorter one (or 0) is itself held back by the
current delay: the first request answers `cooling_off` (no `payee`) and the
same request after the delay goes to the button. So nobody can talk the user
into switching the rule off and paying at once.

### Signing log

Before it releases a signature the device extends a hash chain and stores
it in flash:

```
head(0) = keccak256("ck-log-v4" ‖ pub)
head(n) = keccak256("ck-log-v4" ‖ head(n-1) ‖ n as 32-bit big-endian ‖ keccak256(tx))
```

`sign` returns `log: {n, head}`, `info` reports it, and the idle screen and
the "SIGNED" notice show `#n` and the first 4 bytes of the head. The app
keeps its own copy (`lib/core/services/signing_log.dart`), advanced only for
signatures it asked for. If the device's log moved without the phone, the app
shows an alert: someone made the device sign while it was out of sight. If
the flash write fails, nothing is signed (`storage_error`).

### Button flow

A command that needs the button first gets

```json
← {"id":12,"ok":true,"pending":"button","timeoutMs":30000}
```

(plus `tx`, `payee` and, for a lookalike, `like` = the address it imitates
and `holdMs` for `sign`; `coolMin` for `policy`) while the LED blinks fast. The final response (same
`id`) follows the press, or `button_timeout` after 30 s. While a request is
pending, other commands except `info` and `cancel` get `busy`.

### Lockout and self-wipe

| Consecutive wrong passwords | 1–2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |
|---|---|---|---|---|---|---|---|---|---|
| Wait before the next try | – | 5 s | 15 s | 30 s | 1 min | 5 min | 15 min | 1 h | device erases itself |

A reboot restarts the current delay rather than skipping it. Since version 3
only the paired phone can reach the password check. Holding BOOT for 10 s
also erases the device (factory reset), which creates a new identity key and
forgets the paired phone.

### Errors

```json
← {"id":9,"ok":false,"err":"bad_proof","failures":4,"maxFailures":10,"retryMs":15000}
```

| Code | Meaning |
|---|---|
| `bad_json`, `unknown_cmd`, `bad_param`, `too_long` | malformed request |
| `need_session`, `bad_session` | not in a session, or the session broke (replay, reorder, tampering, wrong pairing key) |
| `not_provisioned` / `already_provisioned` | wrong device state for the command |
| `no_challenge` | no challenge, it expired or was already used |
| `bad_proof` | wrong password; carries `failures`, `maxFailures`, `retryMs` |
| `locked` | waiting out a lockout; `retryMs` says how long |
| `wiped` | that failure was the tenth: the device erased itself |
| `bad_tx`, `unsupported_tx` | the transaction was refused (see the table above) |
| `cooling_off` | the request waits out the cooling-off delay; `retryMs`, `coolMin`, `payee` |
| `busy`, `button_timeout`, `cancelled` | button flow |
| `user_refused` | the user tapped NO on the device's touch screen (firmware 4.3+) |
| `cable_only` | pairing asked for over the radio (above) |
| `no_display`, `no_setup`, `not_shown`, `stale`, `wrong_word`, `backup_failed`, `not_checked` | wallet created on the device (above) |
| `storage_error`, `crypto_error`, `fault` | device problem (flash, crypto, failed self-test) |

The app adds `wrong_device` (identity key differs from the pinned one),
`not_paired` (the device is paired with another phone key),
`handshake_failed` (bad `conf` on an unpaired device), `device_mismatch` (the
device read the transaction differently) and `old_firmware` (`proto` is not 4).

## Example: pairing, login, payment

```
→ {"id":1,"cmd":"hello","epk":"04…"}
← {"id":1,"ok":true,"proto":4,"paired":false,…,"idk":"04…","conf":"…"}   phone checks conf, pins idk
→ {"s":0,"c":"…"}    {"id":2,"cmd":"provision","auth":A,"unwrap":U,"key":…,"pub":…,"phone":…}
← {"s":0,"c":"…"}    {"id":2,"ok":true,"pending":"button","timeoutMs":30000}
                                                              user presses BOOT
← {"s":1,"c":"…"}    {"id":2,"ok":true,"pub":"04…"}
   … later, a new connection …
→ {"id":1,"cmd":"hello",…}      ← "paired":true; both sides mix in z3; phone checks idk and conf
→ challenge → nonce n1;  verify proof=HMAC(A,"ck-verify-v3"‖n1)   (login)
→ challenge → nonce n2;  sign proof=HMAC(A,"ck-sign-v3"‖n2‖keccak256(tx)), unwrap=U, tx=…
← pending button + device's reading + "payee":"new" … user presses BOOT …
← {"ok":true,"sig":"r‖s","tx":{…},"payee":"new","log":{"n":1,"head":"…"}}
```

## Earlier versions

Protocol 1 released a device secret to the phone, which then decrypted the
private key and signed on the phone. Protocol 2 moved the key into the device
but let any phone in range open a session and signed whatever hash it was
given. The app refuses both (`old_firmware`) and their wallet records (the user
sets the wallet up again from the recovery phrase).
