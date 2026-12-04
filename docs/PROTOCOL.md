# CheeseKeeper device protocol (version 1)

The app and the ESP32 exchange newline-terminated JSON objects over one
Bluetooth LE GATT service. The same protocol runs over stdin/stdout in the
PC build of the firmware core (`firmware/host`), which is how the tests
exercise it.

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
  newline after 300 ms of silence (handy with generic BLE tools).
- Requests are at most 512 bytes; responses at most 256.
- One phone at a time; the device restarts advertising when it disconnects.

## Messages

Every request has a `cmd` and an integer `id`, echoed in the response.

```json
→ {"id":7,"cmd":"info"}
← {"id":7,"ok":true,"fw":"1.0.0","proto":1,"provisioned":true,"failures":0,
   "maxFailures":10,"lockedMs":0,"button":true,"pending":false}
```

Errors:

```json
← {"id":9,"ok":false,"err":"bad_proof","failures":4,"maxFailures":10,"retryMs":2000}
```

### Commands

| Command | Request fields | Button | Success response |
|---|---|---|---|
| `info` | – | no | device status (above) |
| `provision` | `auth`: hex(32) | yes | `nonce`: hex(16), `secret`: hex(32), masked |
| `challenge` | – | no | `nonce`: hex(16) |
| `verify` | `proof`: hex(32) | no | `{"ok":true}` |
| `unlock` | `proof`: hex(32) | yes | `secret`: hex(32), masked |
| `wipe` | `proof`: hex(32) | yes | `wiped: true` |
| `cancel` | – | no | `{"ok":true}`; aborts a pending button request |

`provision` only works on an empty device. `verify`, `unlock` and `wipe`
each need a fresh `challenge` first.

When a command needs the button, the device first answers

```json
← {"id":12,"ok":true,"pending":"button","timeoutMs":30000}
```

blinks its LED fast, and sends the final response (same `id`) after the
press, or `button_timeout` after 30 s. While a request is pending, other
commands except `info` and `cancel` get `busy`.

### Error codes

| Code | Meaning |
|---|---|
| `bad_json`, `unknown_cmd`, `bad_param`, `too_long` | malformed request |
| `not_provisioned` / `already_provisioned` | wrong device state for the command |
| `no_challenge` | no challenge, it expired (60 s) or was already used |
| `bad_proof` | wrong password; carries `failures`, `maxFailures`, `retryMs` |
| `locked` | too many recent failures; retry after `retryMs` |
| `wiped` | that failure was the last one: the device erased itself |
| `busy`, `button_timeout`, `cancelled` | button flow |
| `storage_error`, `crypto_error`, `fault` | device problem (flash, crypto self-test) |

## Cryptography

All MACs are HMAC-SHA256. `‖` is concatenation; labels are ASCII.

Phone, from the password:

```
P = PBKDF2-HMAC-SHA256(password, salt16, 210000 iterations, 32 bytes)
A = HMAC(P, "ck-auth-v1")      // given to the device at provisioning
E = HMAC(P, "ck-enc-v1")       // never leaves the phone
```

Device, at provisioning: stores `A` and a fresh random 32-byte secret `S`.

Proofs (phone → device), over the device's one-time 16-byte challenge `n`:

```
proof = HMAC(A, label ‖ n)     label ∈ {"ck-verify-v1", "ck-unlock-v1", "ck-wipe-v1"}
```

Different labels mean a proof for `verify` cannot be replayed as `unlock`.
The device compares in constant time and counts the attempt in flash before
checking it.

Secret transfer (device → phone), for `provision` (fresh nonce sent along)
and `unlock` (the challenge nonce):

```
secret_field = S ⊕ HMAC(A, "ck-xport-v1" ‖ nonce)
```

so `S` never crosses the radio in the clear; only someone who knows `A`
(i.e. the password) can unmask it.

Wallet vault (stored on the phone):

```
W     = HMAC(E, "ck-wrap-v1" ‖ S)
vault = AES-256-GCM(key W, iv 12 random bytes,
                    aad "cheesekeeper-vault-v1:" ‖ lowercase address,
                    plaintext {"pk": hex, "mnemonic": "..."})
```

The vault JSON (`v`, `address`, `kdf`, `iter`, `salt`, `cipher`, `iv`, `ct`,
`deviceId`, `deviceName`) is in `lib/core/crypto/ck_crypto.dart`.

## Example session (pairing, then a payment)

```
→ {"id":1,"cmd":"info"}
← {"id":1,"ok":true,...,"provisioned":false,...}
→ {"id":2,"cmd":"provision","auth":"<A>"}
← {"id":2,"ok":true,"pending":"button","timeoutMs":30000}      (user presses BOOT)
← {"id":2,"ok":true,"nonce":"…","secret":"<masked S>"}
→ {"id":3,"cmd":"challenge"}
← {"id":3,"ok":true,"nonce":"<n>"}
→ {"id":4,"cmd":"verify","proof":"<HMAC(A,'ck-verify-v1'‖n)>"}
← {"id":4,"ok":true}
   … later, to sign a payment …
→ {"id":5,"cmd":"challenge"}
← {"id":5,"ok":true,"nonce":"<n2>"}
→ {"id":6,"cmd":"unlock","proof":"<HMAC(A,'ck-unlock-v1'‖n2)>"}
← {"id":6,"ok":true,"pending":"button","timeoutMs":30000}      (user presses BOOT)
← {"id":6,"ok":true,"secret":"<masked S>"}
```
