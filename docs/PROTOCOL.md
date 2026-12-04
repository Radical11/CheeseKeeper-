# CheeseKeeper device protocol (version 2)

The app and the ESP32 exchange newline-terminated JSON objects over one
Bluetooth LE GATT service. The same protocol runs over stdin/stdout in the
PC build of the firmware core (`firmware/host`), which is how the tests
exercise it. The in-app simulator (`lib/core/device/simulated_device.dart`)
implements it too.

In one paragraph: the phone opens an encrypted, device-authenticated session
with `hello`. Inside it, the phone hands the wallet's private key to the
device once (`provision`); the device stores it encrypted under a key that
needs both the password and a device-only secret. From then on the key never
leaves the device: each payment is a `sign` request carrying a password proof
and the transaction hash, and the device signs (secp256k1) only after its
BOOT button is pressed.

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
- Request lines are at most 1536 bytes (a sealed `provision` is about 0.9 KB);
  decrypted requests at most 640; response lines at most 2 KB.
- One phone at a time. A new connection, or a disconnect, ends the session
  and cancels any pending request.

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
tag closes the session (`bad_session`); the phone must `hello` again.

## Session handshake (`hello`)

```
→ {"id":1,"cmd":"hello","epk":"<phone ephemeral P-256 public key, 65 bytes hex>"}
← {"id":1,"ok":true,"proto":2,"fw":"2.0.0","provisioned":true,
   "epk":"<device ephemeral key>","idk":"<device identity key>","conf":"<hex(32)>"}
```

Both sides compute (`‖` is concatenation, labels are ASCII, MACs are
HMAC-SHA256):

```
z1   = ECDH(phone ephemeral, device ephemeral)        x-coordinate, 32 bytes
z2   = ECDH(phone ephemeral, device identity)
th   = HMAC("ck-hello-v2", epk_phone ‖ epk_device ‖ idk)    transcript hash
okm  = HKDF-SHA256(salt th, ikm z1 ‖ z2, info "ck-session-v2", 96 bytes)
k_pd = okm[0..32]     phone → device key
k_dp = okm[32..64]    device → phone key
conf = HMAC(okm[64..96], "ck-confirm-v2")
nonce(dir, seq) = dir(4 bytes: "ckpd" or "ckdp") ‖ 0x00000000 ‖ seq (uint32 big-endian)
AAD  = "ck-msg-v2"
```

`z2` means only the holder of the identity private key can derive the
session keys, and the phone checks `conf` before sending anything. The `hello`
reply itself is plaintext; the session starts with the next message.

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
A = HMAC(P, "ck-auth-v2")       proves the password to the device
U = HMAC(P, "ck-unwrap-v2")     lets the device open the wallet key
```

`A` and `U` are wiped from memory after each request.

## Commands

Every request has a `cmd` and an integer `id`, echoed in the response.

| Command | Request fields | Button | Success response |
|---|---|---|---|
| `info` | – | no | status (below); plaintext or sealed |
| `hello` | `epk` | no | handshake (above); plaintext |
| `provision` | `auth` = A, `unwrap` = U, `key` = wallet private key (32 bytes), `pub` = its secp256k1 public key (65 bytes) | yes | `pub` |
| `challenge` | – | no | `nonce`: hex(16) |
| `verify` | `proof` | no | `{"ok":true}` (login) |
| `sign` | `proof`, `unwrap` = U, `hash`: hex(32) | yes | `sig`: hex(64) = r ‖ s |
| `wipe` | `proof` | yes | `wiped: true` |
| `cancel` | – | no | `{"ok":true}`; the pending request gets `cancelled` |

```json
→ {"id":7,"cmd":"info"}
← {"id":7,"ok":true,"fw":"2.0.0","proto":2,"provisioned":true,"failures":0,
   "maxFailures":10,"lockedMs":0,"button":true,"pending":false,"session":true}
```

### provision

Only on an empty device. The device checks that `key` really belongs to
`pub`, waits for the button, then:

```
S       = 32 random bytes                           (device secret)
K       = HMAC(U, "ck-wrap-v2" ‖ S)
wrapped = iv(12 random) ‖ AES-256-GCM(K, iv, aad "ck-wkey-v2" ‖ pub, key)
stores  A, S, wrapped, pub;  forgets U and key
```

The phone then wipes its copy of the private key. It keeps only the
*wallet record*: address, public key, salt, iteration count, device id and
pinned identity key (`lib/core/crypto/ck_crypto.dart`, `WalletRecord`). The
record holds no secret.

### Proofs

`verify`, `sign` and `wipe` each need a fresh `challenge` (single-use, valid
60 s). The proof is

```
proof = HMAC(A, label ‖ nonce ‖ extra)
  verify: label "ck-verify-v2", extra empty
  sign:   label "ck-sign-v2",   extra = the 32-byte hash being signed
  wipe:   label "ck-wipe-v2",   extra empty
```

so a proof cannot be reused for another action or another transaction.

The device consumes the challenge, **records the attempt as a failure in
flash before checking it**, compares in constant time and clears the counter
only on success. For `sign` it also opens `wrapped` with `U` before asking
for the button; a correct proof with a wrong `U` also counts as a failure.

### sign

After the button press the device decrypts the wallet key, signs `hash` with
ECDSA on secp256k1 (the ESP32 uses RFC 6979 deterministic nonces through
mbedTLS PSA; the PC build uses Windows CNG), wipes the key and returns `r ‖ s`.
The phone normalises `s` to the low half of the curve order (EIP-2), finds the
recovery id by recovering the public key and comparing it with the record,
and assembles the signed transaction (legacy EIP-155 or EIP-1559 type 2).
It never broadcasts a signature that does not recover to the wallet address.

### Button flow

A command that needs the button first gets

```json
← {"id":12,"ok":true,"pending":"button","timeoutMs":30000}
```

while the LED blinks fast. The final response (same `id`) follows the press,
or `button_timeout` after 30 s. While a request is pending, other commands
except `info` and `cancel` get `busy`.

### Lockout and self-wipe

| Consecutive wrong passwords | 1–2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 |
|---|---|---|---|---|---|---|---|---|---|
| Wait before the next try | – | 5 s | 15 s | 30 s | 1 min | 5 min | 15 min | 1 h | device erases itself |

A reboot restarts the current delay rather than skipping it. Holding BOOT
for 10 s also erases the device (factory reset), which creates a new identity
key.

### Errors

```json
← {"id":9,"ok":false,"err":"bad_proof","failures":4,"maxFailures":10,"retryMs":15000}
```

| Code | Meaning |
|---|---|
| `bad_json`, `unknown_cmd`, `bad_param`, `too_long` | malformed request |
| `need_session`, `bad_session` | not in a session, or the session broke (replay, reorder, tampering) |
| `not_provisioned` / `already_provisioned` | wrong device state for the command |
| `no_challenge` | no challenge, it expired or was already used |
| `bad_proof` | wrong password; carries `failures`, `maxFailures`, `retryMs` |
| `locked` | waiting out a lockout; `retryMs` says how long |
| `wiped` | that failure was the tenth: the device erased itself |
| `busy`, `button_timeout`, `cancelled` | button flow |
| `storage_error`, `crypto_error`, `fault` | device problem (flash, crypto, failed self-test) |

The app adds `wrong_device` (identity key differs from the pinned one),
`handshake_failed` (bad `conf`) and `old_firmware` (`proto` below 2).

## Example: pairing, login, payment

```
→ {"id":1,"cmd":"hello","epk":"04…"}
← {"id":1,"ok":true,"proto":2,…,"idk":"04…","conf":"…"}      phone checks conf, pins idk
→ {"s":0,"c":"…"}    {"id":2,"cmd":"provision","auth":A,"unwrap":U,"key":…,"pub":…}
← {"s":0,"c":"…"}    {"id":2,"ok":true,"pending":"button","timeoutMs":30000}
                                                              user presses BOOT
← {"s":1,"c":"…"}    {"id":2,"ok":true,"pub":"04…"}
   … later, a new connection …
→ {"id":1,"cmd":"hello",…}      ← handshake; phone checks idk == pinned
→ challenge → nonce n1;  verify proof=HMAC(A,"ck-verify-v2"‖n1)   (login)
→ challenge → nonce n2;  sign proof=HMAC(A,"ck-sign-v2"‖n2‖h), unwrap=U, hash=h
← pending button … user presses BOOT … ← {"ok":true,"sig":"r‖s"}
```

## Version 1

Protocol 1 released a device secret to the phone, which then decrypted the
private key and signed on the phone. Version 2 replaces it entirely: the app
refuses version 1 devices (`old_firmware`) and version 1 wallet records (the
user sets the wallet up again from the recovery phrase).
