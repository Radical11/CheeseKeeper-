# CheeseKeeper device protocol (version 3)

The app and the ESP32 exchange newline-terminated JSON objects over one
Bluetooth LE GATT service. The same protocol runs over stdin/stdout in the
PC build of the firmware core (`firmware/host`), which is how the tests
exercise it. The in-app simulator (`lib/core/device/simulated_device.dart`)
implements it too.

In one paragraph: the phone opens an encrypted, mutually authenticated session
with `hello`. Inside it, the phone hands the wallet's private key and its own
pairing public key to the device once (`provision`); the device stores the
wallet key encrypted under a key that needs both the password and a
device-only secret, and from then on opens sessions only for that phone. The
key never leaves the device. Each payment is a `sign` request carrying a
password proof and the full unsigned transaction: the device hashes and
decodes it itself, refuses anything but a plain ETH or ERC-20 transfer,
prints what it is about to sign, and signs (secp256k1) only after its BOOT
button is pressed.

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
← {"id":1,"ok":true,"proto":3,"fw":"3.1.0","provisioned":true,"paired":true,
   "display":true,"epk":"<device ephemeral key>","idk":"<device identity key>","conf":"<hex(32)>"}
```

`display` (also in `info`) says the device has its own screen; the app then
tells the user to check the request there. It is informational only: nothing
in the protocol depends on it.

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

`A` and `U` are wiped from memory after each request.

## Commands

Every request has a `cmd` and an integer `id`, echoed in the response.

| Command | Request fields | Button | Success response |
|---|---|---|---|
| `info` | – | no | status (below); plaintext or sealed |
| `hello` | `epk` | no | handshake (above); plaintext |
| `provision` | `auth` = A, `unwrap` = U, `key` = wallet private key (32 bytes), `pub` = its secp256k1 public key (65 bytes), `phone` = the phone's P-256 pairing public key (65 bytes) | yes | `pub` |
| `challenge` | – | no | `nonce`: hex(16) |
| `verify` | `proof` | no | `{"ok":true}` (login) |
| `sign` | `proof`, `unwrap` = U, `tx` = the unsigned transaction (hex, ≤ 400 bytes) | yes | `sig`: hex(64) = r ‖ s, `tx`: the device's reading (below) |
| `wipe` | `proof` | yes | `wiped: true` |
| `cancel` | – | no | `{"ok":true}`; the pending request gets `cancelled` |

```json
→ {"id":7,"cmd":"info"}
← {"id":7,"ok":true,"fw":"3.1.0","proto":3,"provisioned":true,"paired":true,"failures":0,
   "maxFailures":10,"lockedMs":0,"button":true,"pending":false,"session":true,"display":true}
```

### provision

Only on an empty device. The device checks that `key` really belongs to
`pub` and that `phone` is a valid P-256 point, waits for the button, then:

```
S       = 32 random bytes                           (device secret)
K       = HMAC(U, "ck-wrap-v3" ‖ S)
wrapped = iv(12 random) ‖ AES-256-GCM(K, iv, aad "ck-wkey-v3" ‖ pub, key)
stores  A, S, wrapped, pub, phone;  forgets U and key
```

The phone then wipes its copy of the private key. It keeps only the
*wallet record* (`lib/core/crypto/ck_crypto.dart`, `WalletRecord`): address,
public key, salt, iteration count, device id, pinned identity key and its own
pairing key. The record holds no wallet secret; the pairing key only lets this
phone open sessions.

### Proofs

`verify`, `sign` and `wipe` each need a fresh `challenge` (single-use, valid
60 s). The proof is

```
proof = HMAC(A, label ‖ nonce ‖ extra)
  verify: label "ck-verify-v3", extra empty
  sign:   label "ck-sign-v3",   extra = keccak256(tx), computed by each side itself
  wipe:   label "ck-wipe-v3",   extra empty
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

### Button flow

A command that needs the button first gets

```json
← {"id":12,"ok":true,"pending":"button","timeoutMs":30000}
```

(plus `tx` for `sign`) while the LED blinks fast. The final response (same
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
| `busy`, `button_timeout`, `cancelled` | button flow |
| `storage_error`, `crypto_error`, `fault` | device problem (flash, crypto, failed self-test) |

The app adds `wrong_device` (identity key differs from the pinned one),
`not_paired` (the device is paired with another phone key),
`handshake_failed` (bad `conf` on an unpaired device), `device_mismatch` (the
device read the transaction differently) and `old_firmware` (`proto` is not 3).

## Example: pairing, login, payment

```
→ {"id":1,"cmd":"hello","epk":"04…"}
← {"id":1,"ok":true,"proto":3,"paired":false,…,"idk":"04…","conf":"…"}   phone checks conf, pins idk
→ {"s":0,"c":"…"}    {"id":2,"cmd":"provision","auth":A,"unwrap":U,"key":…,"pub":…,"phone":…}
← {"s":0,"c":"…"}    {"id":2,"ok":true,"pending":"button","timeoutMs":30000}
                                                              user presses BOOT
← {"s":1,"c":"…"}    {"id":2,"ok":true,"pub":"04…"}
   … later, a new connection …
→ {"id":1,"cmd":"hello",…}      ← "paired":true; both sides mix in z3; phone checks idk and conf
→ challenge → nonce n1;  verify proof=HMAC(A,"ck-verify-v3"‖n1)   (login)
→ challenge → nonce n2;  sign proof=HMAC(A,"ck-sign-v3"‖n2‖keccak256(tx)), unwrap=U, tx=…
← pending button + device's reading … user presses BOOT … ← {"ok":true,"sig":"r‖s","tx":{…}}
```

## Earlier versions

Protocol 1 released a device secret to the phone, which then decrypted the
private key and signed on the phone. Protocol 2 moved the key into the device
but let any phone in range open a session and signed whatever hash it was
given. The app refuses both (`old_firmware`) and their wallet records (the user
sets the wallet up again from the recovery phrase).
