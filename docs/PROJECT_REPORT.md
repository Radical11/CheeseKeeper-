# CheeseKeeper Project Report

As of 2026-12-06 · Vihaan Jain

## Executive summary

CheeseKeeper is a working Ethereum hardware wallet built from a $5 ESP32 board, a $4 colour screen and an Android or browser app; on 2026-12-06 it signed a real payment on the public Sepolia network (transaction `0x39ef3e1f…0c74ff41`, block 12283306). The private key lives inside the ESP32, encrypted under a key that needs both the owner's password and a secret that never leaves the board, and nothing is signed without a physical button press.

Beyond the standard hardware-wallet model it adds four protections that mainstream wallets do not ship: payee memory with a lookalike-address (address-poisoning) guard, an optional cooling-off delay for new payees, the phone's secure hardware as a second key, and a tamper-evident signing log. It refuses blind signing (approvals, permits, messages) and works as MetaMask's QR hardware wallet (ERC-4527), checked against MetaMask's own keyring code.

| Measure | Result |
| --- | --- |
| Automated tests | 180 passed, 0 failed, 1 skipped (needs a local chain) |
| Protocol fuzzing (AddressSanitizer, model-checked) | 0 invariant failures over many seeds × 30,000–40,000 steps |
| Planted-bug (mutation) detection | 7 of 7 caught (100%) |
| App vs firmware transaction decoding | 200,000 fuzzed transactions, 0 mismatches |
| MetaMask keyring end-to-end | 5 of 5 repeated runs passed, on both device implementations |
| Real bugs found and fixed | 7 (1 by fuzzing, 6 on real hardware) |
| Firmware size, classic ESP32 (Huge APP partition) | 42% of flash |
| Code | about 10,600 lines Dart app, 4,800 lines C/C++ firmware, 2,600 lines tests |

Status: a functional prototype for test networks. Since firmware 4.2 the board creates the wallet itself: the 12 words appear only on its screen and the phone or laptop never sees them. It is not audited, and flash encryption and secure boot are not yet enabled; the security analysis and roadmap below set out what a deployable version needs.

## Target audience and market gap

The wallet targets people who hold modest amounts of crypto and lose it to scams and malware rather than to lab attacks, and who will not pay $80–$250 for a commercial hardware wallet.

| Audience | What they need | What CheeseKeeper offers |
| --- | --- | --- |
| Everyday holders using MetaMask or another software wallet | Protection from malware, phishing and address poisoning | Key off the computer, device-side checks, MetaMask works unchanged |
| Students, makers and developers | An open hardware wallet they can build and inspect | Sub-$10 parts, open firmware and app, simulator, test suite |
| Educators and security researchers | A teachable design with every layer visible | Documented protocol, fuzzer, threat model, test vectors |
| Hackathon and resume reviewers | Evidence of security engineering | Real on-chain transactions, fuzzing results, MetaMask compatibility tests |

**The gap it plays into.** Most crypto losses now come from the user approving the wrong thing, not from stolen hardware: approval and permit phishing, address-poisoning lookalikes, and pressure scams. Mainstream hardware wallets protect the key well but still sign approvals and permits, keep no memory of whom you paid, and never make a rushed first payment wait. CheeseKeeper sits in that gap: a cheap device that defends the owner's decisions as well as the key, and pairs with the wallet people already use (MetaMask).

**Price point.** Parts cost about $5 (ESP32 DevKit) + $4 (2.4" ILI9341 screen) + $1–$2 (secure element, planned), against $79–$249 for mainstream devices; prices are approximate retail figures, not sourced quotes.

## What we built and what is different

CheeseKeeper has three parts: an ESP32 signer with its own screen, a Flutter app (Android and browser), and a Bluetooth protocol between them that stays secure even when the radio link is fully observed.

**Device (ESP32 firmware 4.1.0).**

- Stores the wallet key encrypted (AES-256-GCM) under a key that needs the password-derived key and a device-only secret.
- Decodes every transaction itself and signs only plain ETH transfers and ERC-20 `transfer` calls with a chain ID; refuses approvals, permits, contract calls, contract creation and malformed encodings.
- Shows the payment on its own screen (0.96"/1.3" OLED or 2.4" colour TFT): network, amount, full recipient address, fee, nonce.
- Signs only after a press of its BOOT button; ten wrong passwords erase it, with growing delays in between.
- Bluetooth hardening: invisible unless BOOT was pressed in the last 60 s, a fresh random address each time, −6 dBm transmit power.

**App (Flutter, Android and Chrome/Edge).**

- Ethereum wallet: Sepolia, mainnet, local and custom networks; EIP-1559 fees; ERC-20 tokens; EIP-681 payment QR codes; history with explorer links.
- Builds transactions, checks the device decoded them the same way, and broadcasts.
- MetaMask bridge: shows the account QR code, scans MetaMask's animated sign requests, has the device sign, shows the answer QR code.
- A cheese-themed interface with "the Keeper" mascot, whose face follows the device state.

**What is different from other wallets.**

| Feature | What it does | Common in mainstream wallets? |
| --- | --- | --- |
| Payee memory + lookalike guard | Marks each payee known / NEW PAYEE / LOOKALIKE; a lookalike signs only after a 5-second hold | No |
| Cooling-off | Optional delay (up to 24 h) for a first payment to a new address; weakening the rule waits too | No |
| Phone key share | A secret in the phone's StrongBox/TEE is mixed into the password keys: password + device is not enough | No |
| Signing log | Device keeps a hash chain of every signature; the phone flags any it did not ask for | No |
| No blind signing | Refuses approvals, permits and messages it cannot show in full | No: allowed, usually with a warning |
| Dual-key unlock | Key needs password and device secret together, cryptographically, not just a PIN check | Partly |
| MetaMask QR (ERC-4527) | Same standard Keystone uses, so MetaMask needs no plug-in | Some devices |

## Architecture and algorithmic flow

The design rests on one rule: the wallet key is only ever decrypted inside the ESP32, and only when the owner's password, the device's own secret and a button press come together.

![CheeseKeeper architecture: the wallet key never leaves the ESP32; every other part is untrusted](report/architecture.png)

The app and MetaMask are treated as untrusted: they build and broadcast transactions, but the device decodes and displays what it signs.

**Cryptographic building blocks**

| Purpose | Algorithm |
| --- | --- |
| Password stretching | PBKDF2-HMAC-SHA256, 600,000 iterations, 16-byte random salt |
| Phone second factor | HMAC-SHA256 inside the Android Keystore (StrongBox or TEE); software key in the browser build |
| Key separation | HMAC-SHA256 with a distinct label per purpose (`ck-auth-v3`, `ck-unwrap-v3`, …) |
| Key storage on the device | AES-256-GCM under a key derived from the password key and the device secret S |
| Password proofs | HMAC-SHA256 over a one-time 16-byte challenge (and the transaction hash when signing) |
| Phone–device link | ECDH on P-256 (up to three shared secrets), HKDF-SHA256, AES-256-GCM with 32-bit sequence numbers |
| Device identity | P-256 key; fingerprint = first 8 bytes of SHA-256, shown as XXXX-XXXX-XXXX-XXXX |
| Transaction signing | ECDSA on secp256k1, RFC 6979 deterministic nonces, low-s (EIP-2) |
| Hashing for Ethereum | Keccak-256 |
| Recovery phrase | BIP-39 (PBKDF2-HMAC-SHA512, 2,048 rounds), BIP-32 (HMAC-SHA512), path m/44'/60'/0'/0/0 |
| Payee list | AES-256-GCM under HMAC(U, "ck-payees-v4" ‖ S) |
| Signing log | Keccak-256 hash chain |
| Randomness | ESP32 hardware RNG, used only while the radio is on |

**Key schedule**

```math
\begin{aligned}
P &= \mathrm{PBKDF2}_{\mathrm{HMAC\text{-}SHA256}}(\text{password},\ \text{salt},\ 600000) \\
q &= \mathrm{HMAC}_{K_{\mathrm{phone}}}\big(\mathrm{HMAC}_{P}(\text{ck-share-in-v4})\big) \\
P' &= \mathrm{HMAC}_{P}(\text{ck-share-v4} \parallel q) \\
A &= \mathrm{HMAC}_{P'}(\text{ck-auth-v3}), \qquad U = \mathrm{HMAC}_{P'}(\text{ck-unwrap-v3}) \\
K &= \mathrm{HMAC}_{U}(\text{ck-wrap-v3} \parallel S) \\
\text{wrapped} &= \mathrm{AES\text{-}256\text{-}GCM}_{K}(\text{iv},\ \text{key};\ \text{aad} = \text{ck-wkey-v3} \parallel \text{pub}) \\
\text{proof} &= \mathrm{HMAC}_{A}\big(\text{ck-sign-v3} \parallel \text{nonce} \parallel \mathrm{keccak256}(\text{tx})\big) \\
\text{head}_n &= \mathrm{keccak256}(\text{ck-log-v4} \parallel \text{head}_{n-1} \parallel n \parallel \mathrm{keccak256}(\text{tx}))
\end{aligned}
```

The device stores A, S and the wrapped key; it never stores the password, P, P' or U.

**Bluetooth session**

1. The phone sends an ephemeral P-256 key; the device answers with its own ephemeral key and its identity key.
2. Both compute up to three ECDH secrets: ephemeral–ephemeral, phone ephemeral–device identity, and (once paired) phone pairing key–device ephemeral.
3. A transcript hash and HKDF-SHA256 give 96 bytes: two AES-256-GCM keys and a confirmation key; both sides prove they hold them.
4. Every message is AES-256-GCM with a sequence number in the nonce; a wrong number or failed tag ends the session and cancels any waiting request.

**Setup: wallet created on the device (firmware 4.2, board with a screen)**

1. The app connects, opens the session and shows the device ID; the user compares it with the board's screen.
2. The user sets a password; the app derives P, P' (with the phone key share), A and U, and sends A, U, its pairing public key and 32 random bytes (`generate`).
3. The device draws 32 bytes from its hardware RNG, mixes in the app's bytes with HMAC keyed by its own draw, and turns the first 16 bytes into 12 BIP-39 words; PBKDF2-HMAC-SHA512 and BIP-32 give the key at m/44'/60'/0'/0/0 and the public account key at m/44'/60'/0' (2.2 s on the ESP32).
4. The screen shows the words three at a time (BOOT turns the page), then asks for two of them with three candidates each; the user taps the letter in the app, and only the letter is sent (`confirm`).
5. After the BOOT press (`finish`) the device creates S and stores the wrapped key as below; the app receives only the public key and account key.

**Setup: wallet created on the host (boards without a screen, restore, import)**

1. The app creates (or takes) the 12-word phrase, derives the key and the public account key.
2. The user sets a password; the app derives P, P', A and U.
3. The app sends the key, A, U and its pairing public key inside the session; the device creates S, wraps and stores the key, and waits for a BOOT press; the app then wipes its copy.

**Signing a payment**

1. The app builds the unsigned transaction (EIP-1559 or EIP-155) and decodes it with its own copy of the device's rules.
2. It asks for a one-time challenge and sends the proof, U and the transaction inside the session.
3. The device checks the proof in constant time, decodes the transaction, refuses anything but a transfer, and checks payee memory and cooling-off.
4. It shows the payment; the owner presses BOOT (or holds it 5 s for a lookalike address).
5. The device unwraps the key, extends the signing log, signs with ECDSA secp256k1 and wipes the key.
6. The app checks the device's reading matches its own, normalises the signature, broadcasts, and checks the log.

**MetaMask (ERC-4527)**

1. The app shows the public account key as a QR code (crypto-hdkey); MetaMask derives Account 1 from it.
2. MetaMask shows an animated eth-sign-request; the app scans it, decodes the fountain-coded frames, and checks wallet fingerprint, path, address, chain and type.
3. The payment then goes through the same signing steps on the device.
4. The app shows an eth-signature QR code carrying MetaMask's request ID; MetaMask broadcasts.

## Development history: trials, errors and changes

The wallet went through four protocol versions in three days, each fixing weaknesses found in the one before; real hardware then exposed six bugs that no simulator had shown.

| Date | Change (commit) | Trial, error or finding behind it |
| --- | --- | --- |
| 2026-12-07 | Wallet created on the device, firmware 4.2.0 | Gap 1 below: the host made the seed. Tests that read the words off the rendered screen found two display bugs before any hardware run (a page title cut off at "OF..."; the first press after a wrong answer skipped words 1-3); the fuzz build had been broken since the colour-screen commit. A second security pass: the boot self-test compared only the first 4 bytes of each digest (now full digests, PBKDF2 and a BIP-32 test vector); the phone saved its wallet record only after a final check, so a link lost in between left a device no phone could open (now saved first); a new wallet-creation fuzzer, whose first leak check missed a planted leak in the very reply that created the words (fixed) |
| 2026-12-06 | Bluetooth hardening, firmware 4.1.0 (`416bc72`) | Threat review: an always-visible device with a fixed address can be tracked and probed; now visible only after BOOT, random address, −6 dBm |
| 2026-12-06 | First real Sepolia payment signed by the ESP32 | Funded 0.05 ETH from Google's faucet; sent 0.001 ETH; success in block 12283306 |
| 2026-12-06 | Web Bluetooth notification workaround (`7dbc1d4`) | Chrome stalled at "setNotifyValue timed out after 15 s": the Bluetooth library's web backend never reports a step its core waits for |
| 2026-12-06 | Web: chooser explanation and login fix (`840304d`, `458a524`) | The app's embedded browser cannot show Bluetooth device choosers ("No CheeseKeeper found"); Chrome gives a device a new ID per visit, which broke login |
| 2026-12-06 | Pivot from phone to laptop | Phone Bluetooth stayed unreliable; the user chose the laptop in Chrome for the demo |
| 2026-12-06 | Fix pairing on a real phone (`cc57dcc`) | Pairing failed with "Cannot modify an unmodifiable list": the Android Keystore returns read-only bytes, which the app tried to wipe |
| 2026-12-06 | Recovery phrase exposure | A debugging screenshot captured the first wallet's 12 words; the wallet was discarded and set up again |
| 2026-12-06 | Bluetooth connect retry (`4428947`) | Phone failed with status 147 (connection timeout) while a laptop connected first time; the phone's stack was stuck, cleared by a Bluetooth restart; app now stops scanning before connecting and retries |
| 2026-12-06 | MetaMask support (`ccbe485`) | Compatibility test failed once in a full run: it dropped frames of an animated QR and sometimes had too few left; the test now gets more frames, then passed 5 of 5 runs |
| 2026-12-06 | Colour screen; Bluetooth fix (`4f93b88`) | First run on a real ESP32: Bluetooth never started; ESP32 core 4.0 rejects a characteristic with read permission but no read property |
| 2026-12-05 | New look and Keeper mascot (`fabdac5`) | Generic dark/gold UI replaced by a cheese-cellar palette and a reactive mascot |
| 2026-12-05 | Security pass, firmware 4.0.1 (`739efd4`) | The new fuzzer found that a request waiting for the button outlived a broken session and its signature was then sent unencrypted; seven false alarms in the fuzzer's own model were fixed along the way |
| 2026-12-05 | Protocol 4, firmware 4.0.0 (`69b05da`) | Payee memory, cooling-off, phone key share and signing log, against scams that target the owner's decisions |
| 2026-12-04 | Optional OLED screen, firmware 3.1.0 (`8e79975`) | Without a screen the user had to trust the phone's display |
| 2026-12-04 | Protocol 3 (`9ce8da5`) | Protocol 2 let any phone in range open a session and burn password tries, and the device signed any 32-byte hash blindly |
| 2026-12-04 | Protocol 2 (`8b2bfb9`) | Review of protocol 1: the device released its secret to the phone, the phone decrypted the key to sign, and Bluetooth was unencrypted |
| 2026-12-04 | Port to ESP32 core 4.x (`3c8808a`) | New BLE API; mbedTLS 4 no longer exposes its HMAC function, so HMAC was rebuilt on SHA-256 and checked against RFC 4231 at boot; a test-chain funding script used the wrong key |
| 2026-12-04 | Rebuild as a dual-key wallet (`bf7ad51`) | The 2025 team app had no real key protection; rebuilt with ESP32 firmware, challenge/response and a PC simulator |
| 2025-09-23 | Original Flutter app (`4677351`) | Team project baseline: user interface only |

Decisions that held up: a portable firmware core that runs on both the ESP32 and a PC (so every protocol test runs against the real firmware logic), cryptography on top of Bluetooth instead of Bluetooth pairing, and refusing anything the device cannot display.

## Verification results

Every automated check now passes: 180 of 180 runnable tests, 9 of 9 planted bugs caught, and 0 mismatches across 200,000 fuzzed transactions; the one real bug the fuzzer found was fixed in firmware 4.0.1.

| Check | Scope | Passed | Failed | Rate |
| --- | --- | --- | --- | --- |
| Full test suite (`flutter test`) | 181 tests; 1 skipped without a local chain | 180 | 0 | 100% of runnable |
| Wallet created on the device | firmware BIP-39/PBKDF2-SHA512/BIP-32 vs the app on 21 phrases; full flow, wrong answers, ordering, reconnect, timeout and a link lost after storing, on both implementations | 17 | 0 | 100% |
| Protocol and security suite | 77 tests, run against the real firmware core and the app's simulator | 77 | 0 | 100% |
| MetaMask QR layer | 32 tests incl. reference vectors from MetaMask's libraries | 32 | 0 | 100% |
| MetaMask keyring end-to-end | 5 repeated runs × 2 device implementations | 10 | 0 | 100% (after one test fix) |
| Planted bugs (mutation testing) | 9 deliberate security bugs in the firmware | 9 caught | 0 missed | 100% |
| Protocol fuzzer (AddressSanitizer) | many seeds × 30,000–40,000 steps, with and without failing flash writes | no violation | 1 real bug, fixed | — |
| Wallet-creation fuzzer (AddressSanitizer) | 3 seeds × 2,000 steps, with and without failing flash writes | no violation | 0 | — |
| Transaction-parser fuzzer | 100,000–300,000 inputs per seed | no memory error | 0 | — |
| App vs firmware decoding | 200,000 fuzzed transactions | 200,000 agree | 0 | 100% |
| Damaged QR codes | 5,000 random corruptions | no crash | 0 | 100% |
| Firmware builds | ESP32 (Huge APP 42%, default 97–98% before 4.2), ESP32-S3 60%, ESP32-C3 65% | 4 | 0 | 100% |

![Automated tests grew from 40 to 163 across eight milestones](report/tests-by-milestone.png)

The suite grew with each protocol version; the biggest jump (+33) came with MetaMask support, whose tests run MetaMask's own keyring code against the app.

## Real-hardware runs

On real hardware the device itself worked once one firmware bug was fixed; the variable results came from the host side: the phone's Bluetooth stack, browser support and a library bug.

**Setup used:** ESP32 DevKit (classic ESP32, CP2102 USB) with a 2.4" ILI9341 SPI screen (CS D5, RESET TX2/17, DC RX2/16, MOSI D23, SCK D18, LED D4); OnePlus CPH2467 phone on Android 15; Windows laptop with Chrome.

| Run | Result | Cause and fix |
| --- | --- | --- |
| First boot, firmware 4.0.1 | Fail: self-test passed but Bluetooth never started | ESP32 core 4.0 rejected the reply characteristic (read permission without read property); fixed, then advertising worked |
| Colour screen | Pass: "colour screen enabled" at boot; layout checked in the simulator's renders | No way to detect the panel without its MISO line, so it is enabled by a setting |
| Laptop Bluetooth test (Python, bleak) | Pass first time: connect, service found, `info` answered | Proved the device was fine while the phone failed |
| Phone connect, several attempts | Fail: status 147 (connection timeout) after 1.4–15 s; the board never saw the request | Phone stack stuck on stale entries and busy with other devices; a Bluetooth restart fixed it; app now stops scanning first and retries |
| Phone pairing | Fail: "Cannot modify an unmodifiable list" | Keystore bytes are read-only; fixed (`cc57dcc`) |
| Browser panel inside the app | Fail: "No CheeseKeeper found" | Embedded browsers cannot show the Bluetooth chooser; use Chrome or Edge |
| Chrome on the laptop | Fail, then pass: notifications timed out after 15 s | Library bug in the web backend; workaround (`7dbc1d4`) |
| Wallet setup and unlock in Chrome | Pass: paired, MetaMask account key stored | — |
| Faucet funding (Google Cloud Web3) | Pass: 0.05 Sepolia ETH | Sent by Claude in Chrome on the user's request |
| Payment signed by the ESP32 | Pass: 0.001 ETH, EIP-1559, success in block 12283306 | User entered the password and pressed BOOT |
| Firmware 4.1.0 flash | Pass: wallet kept, random address, −6 dBm, laptop session opened | The board hiding itself after 60 s is not yet observed, because a session stayed open during the test |
| Firmware 4.2.0 flash | Pass: self-test (now with SHA-512, RIPEMD-160, HMAC-SHA512 and BIP-39 vectors), wallet kept | A bench build derived the BIP-39 test phrase's key on the chip: seed 655 ms, BIP-32 path 1,551 ms, key correct. Creating a wallet on the board itself needs the board reset first (BOOT held 10 s) |

**On-chain evidence (Sepolia):**

- Faucet deposit: `0x47a87db82153c70e35dfb205d865500e6288bdc47cee99a6ec6369e21729e798`
- Payment signed by the device: [`0x39ef3e1f4d03d02c24056099047c9ffdc087695c37cdff1bf7c2e1290c74ff41`](https://sepolia.etherscan.io/tx/0x39ef3e1f4d03d02c24056099047c9ffdc087695c37cdff1bf7c2e1290c74ff41), nonce 0, to `0x5aAeb605…1BeAed`
- Wallet address: [`0x4E6be00732c368d0759E4A74D46bAc39c82e1fC8`](https://sepolia.etherscan.io/address/0x4E6be00732c368d0759E4A74D46bAc39c82e1fC8), balance after: about 0.049 ETH

Not yet run on hardware: the MetaMask QR flow end to end (tested against MetaMask's code, not the app), the lookalike and cooling-off flows on the device screen, and a release build of the Android app.

## Security analysis: gaps and attack types

Of 25 attack types reviewed, 9 (36%) are mitigated, 10 (40%) partly mitigated and 6 (24%) open; the open ones that matter are firmware replacement by someone with brief physical access and reading the board's unencrypted flash.

The worst gap, the phone or laptop generating the recovery phrase and private key at setup, is closed by firmware 4.2 for wallets created on the board. What remains is the chip itself: the ESP32 is a general-purpose chip with flash encryption and secure boot not yet enabled. Percentages are a count over this list, not a probability of attack.

| # | Attack | Attacker needs | Status today | Severity | Fix |
| --- | --- | --- | --- | --- | --- |
| 1 | Malware reads the seed or key during setup | Malware on the phone or laptop at setup time | Mitigated (firmware 4.2): the board makes the seed and shows it only on its screen; still open if the user creates or restores the wallet on the host | — | — |
| 2 | Firmware swapped ("evil maid"): fake firmware keeps the stored data and steals the key at the next signing | Two minutes with the board and a USB cable | Open | Critical | Secure boot v2, flash encryption, USB download mode disabled |
| 3 | Flash dump, then offline password guessing | The board; plus the laptop profile, or a weak password | Open | High | Flash and NVS encryption; secure element; strong passphrase; hardware key share |
| 4 | Browser extension or profile copy reads the laptop wallet's storage | A malicious extension, or the Chrome profile | Open (laptop build) | High | Keep secrets out of browser storage; use the Android app for real funds |
| 5 | Power analysis or voltage glitching on the ESP32 | The board and lab equipment | Open | High | Secure element (ATECC608B or OPTIGA Trust M) |
| 6 | Debug build: data read over USB debugging, screenshots allowed | The unlocked demo phone and a cable | Open (demo build) | Medium | Release builds only |
| 7 | Jamming or holding the only Bluetooth connection | A radio nearby | Open (accepted) | Low | None needed: cannot make it sign |
| 8 | Fake board picked during setup | A lookalike device nearby at setup | Partly: user must compare the ID on both screens; a fake board that "creates" the wallet could pick a seed its owner knows | High | Device attestation (a maker-signed identity key) |
| 9 | Keylogger captures the password | Malware on the host | Partly: also needs board, key share and BOOT | Medium | PIN entry on the device's touchscreen |
| 10 | Huge network fee slipped into a payment | Malware on the host | Partly: fee shown only on a later screen page | Medium | Fee cap and fee on the first page |
| 11 | Lookalike (address-poisoning) recipient | Scam address in your history | Partly: caught only for addresses this device paid before | Medium | Larger payee memory; contact names |
| 12 | Rushed or social-engineered payment | Persuasion | Partly: cooling-off exists but is off by default | Medium | Suggest cooling-off at setup |
| 13 | Tracking the device by radio | A scanner nearby | Partly: on-demand visibility and random address, name still unique | Low | Generic name |
| 14 | Malicious blockchain node | Control of the RPC endpoint | Partly: chain ID checked, device signs only what it shows; node sees address and IP | Low | Own node or several nodes |
| 15 | Bluetooth stack exploit | A flaw in Espressif's stack, attacker in range | Partly: exposure cut to 60-second windows | Medium | Keep the ESP32 core updated |
| 16 | Fake recipient shown on a hacked phone screen | Malware on the host | Partly: device screen shows the truth, if the user reads it | Medium | Require the screen; recipient on page one |
| 17 | Supply-chain tampering with dependencies or builds | Compromised package or build machine | Partly: open code, pinned lockfiles, no signed releases | Medium | Reproducible, signed firmware and app releases |
| 18 | Remote malware signs without the user | Malware on the host | Mitigated: needs the BOOT press | — | — |
| 19 | Approval, permit or message phishing (blind signing) | A malicious dApp | Mitigated: refused by device and app | — | — |
| 20 | Replay of an earlier approval | A recorded session | Mitigated: one-time challenges, sequence numbers, EIP-155 | — | — |
| 21 | Eavesdropping on Bluetooth | A sniffer | Mitigated: P-256 ECDH + AES-256-GCM | — | — |
| 22 | Man in the middle after pairing | A relay device | Mitigated: pinned identity key, phone pairing key | — | — |
| 23 | Stranger guessing passwords or forcing a wipe | A phone in range | Mitigated: no session without the pairing key | — | — |
| 24 | Stolen board, online guessing | The board | Mitigated: delays from 5 s to 1 h, wipe after 10 tries | — | — |
| 25 | Stolen phone or laptop alone | The host | Mitigated: no key on it | — | — |

**Side channels.** Remotely there is no practical side channel: password proofs and tags are compared in constant time, the key is never decrypted without the password, and the link is encrypted. With the board in hand and lab equipment, Espressif's own advisories show the ESP32 family is vulnerable to power analysis and voltage glitching, including recovery of flash-encryption keys; security then rests on the password strength and the phone's hardware key share.

## Limitations and restrictions

CheeseKeeper is safe for test networks today and not yet for meaningful mainnet funds; most limits below are deliberate scope choices, a few are hardware constraints.

**Functional scope**

- Signs only ETH transfers and ERC-20 `transfer` calls on EVM chains with a chain ID: no swaps, staking, NFTs, DeFi, message signing or typed data.
- One account per device (m/44'/60'/0'/0/0); MetaMask must use "Account 1".
- Ethereum and EVM networks only; no Bitcoin or other curves.
- Known token names and decimals only for USDC, USDT and DAI (mainnet) and USDC (Sepolia); others show raw units.
- No multisig, no spending limits, no BIP-39 passphrase (25th word).

**Hardware**

- Classic ESP32 is not a secure element; physical lab attacks are realistic.
- Flash encryption, NVS encryption and secure boot are documented but not yet enabled; enabling them burns one-way eFuses.
- The firmware fills 97–98% of the default 1.25 MB app partition on the classic ESP32, so it needs the Huge APP partition (no over-the-air updates).
- The SPI screen cannot be detected without its MISO line; it is enabled by a setting.
- The BOOT button is the only input; there is no on-device PIN entry yet.

**Hosts**

- Android: Bluetooth on some phones (seen on a OnePlus, Android 15) needs a Bluetooth restart after stuck connections.
- Browser: Chrome or Edge only (Web Bluetooth); embedded browsers and Firefox cannot connect; the browser key share is software-only.
- iOS and desktop apps are not built.
- The MetaMask QR flow needs a camera on one side and a screen on the other, so it is awkward with a single laptop.

**Process**

- Not audited by a third party; tested by its author's suites, fuzzers and a code review.
- Firmware and app builds are not signed or reproducible yet.
- The debug Android build used in the demo allows screenshots and USB debugging access to app data.

## Feasible targets

Seven targets bring CheeseKeeper to the security baseline of a standard hardware wallet. The first, a seed created on the device, is done (firmware 4.2); the next two close the remaining critical gaps with existing parts plus a $1–$2 chip. Effort figures are estimates for one developer.

| Target | Baseline a standard hardware wallet sets | CheeseKeeper today | Feasible next step | Estimated effort |
| --- | --- | --- | --- | --- |
| Seed created on the device | The phrase never touches the host | **Done (firmware 4.2):** ESP32 hardware RNG, words shown only on the TFT/OLED, backup quiz by letter | Make it the only option on boards with a screen; device attestation against fake boards | Done |
| Secure boot and flash encryption | Firmware verified at boot; storage encrypted | Off | Enable Secure Boot v2, flash and NVS encryption, secure download mode, JTAG off | 2–3 days, plus a spare board |
| Secure element | Secret and retry counter in tamper-resistant silicon | None | ATECC608B over I2C holds the device secret and enforces the wrong-PIN limit | 2–3 weeks |
| PIN entered on the device | Host never sees the PIN | Password typed on the host | PIN pad on the TFT's touch controller (XPT2046, already on the screen board); keep the phone key share as a second factor | 1–2 weeks |
| Clear signing that cannot be skipped | Screen required; every field shown before approval | Screen optional; fee on a later page | Require a screen; recipient, amount and fee on the first page; device-side fee cap | 3–5 days |
| Signed releases and updates | Signed firmware, verified updates | Manual flashing of unsigned builds | Signing keys plus a reproducible build pipeline for firmware and APK | 1 week |
| Independent review | Published audits, bug bounty | Author's own tests and review | Publish threat model and fuzzers; invite review; small bug bounty | Ongoing |

Where CheeseKeeper already meets or goes past that baseline: refusing blind signing, payee memory with the lookalike hold, cooling-off, the phone key share, and the signing log.

## Scalability and roadmap to a deployable product

The software already scales to any EVM network; what stands between the prototype and a product people can trust with real money is hardening the device, then packaging it.

![Four phases take CheeseKeeper from prototype to a deployable wallet](report/roadmap.png)

Each gate is a pass/fail check before the next phase: no host ever handles the seed; a dumped flash yields nothing usable without the secure element; an outside review finds no critical issue. Durations are estimates.

**What scales already**

- Networks: any EVM chain is a chain-ID entry; layer-2 networks (Base, Arbitrum, Optimism, Polygon) use the same transaction formats the device already decodes.
- Users: the device holds no account state beyond its key, payee list and log, so each unit is independent; the app needs no server.
- Integration: the ERC-4527 QR standard lets MetaMask, and other wallets that support QR hardware signers, use the device without new code on their side.
- Testing: the portable firmware core, simulator and MetaMask oracle let every change be checked without hardware.

**What does not scale yet**

- Manufacturing: DevKit boards and jumper wires; a product needs one PCB with an ESP32-S3 module (pre-certified radio), secure element, screen, button and battery.
- Distribution: debug APK and a locally served web build; a product needs signed store releases and signed firmware updates.
- Trust: no outside audit; a product needs published threat model, reproducible builds and a bug bounty.
- Scope: transfers only; growth needs carefully clear-signed EIP-712 for known message types, never blind signing.

**Deployment checklist**

- [ ] Seed generated on the device and shown only on its screen
- [ ] Secure Boot v2, flash and NVS encryption, secure download mode, JTAG disabled
- [ ] Secure element for the device secret and wrong-PIN counter
- [ ] Screen mandatory; recipient, amount and fee on the first page; fee cap
- [ ] Release builds only; pairing key moved into the Android Keystore
- [ ] Signed, reproducible firmware and app releases
- [ ] Outside security review and bug bounty

## Sources, citations and evidence

**Evidence produced by this project**

- Payment signed by the ESP32, Sepolia: [transaction 0x39ef3e1f…0c74ff41](https://sepolia.etherscan.io/tx/0x39ef3e1f4d03d02c24056099047c9ffdc087695c37cdff1bf7c2e1290c74ff41)
- Wallet address on Sepolia: [0x4E6be007…9c82e1fC8](https://sepolia.etherscan.io/address/0x4E6be00732c368d0759E4A74D46bAc39c82e1fC8)
- Faucet used: [Google Cloud Web3 Sepolia faucet](https://cloud.google.com/application/web3/faucet/ethereum/sepolia)
- Repository docs: [`docs/PROTOCOL.md`](PROTOCOL.md) (wire protocol), [`docs/SECURITY.md`](SECURITY.md) (threat model), [`docs/NOVELTY.md`](NOVELTY.md) (prior art for the four protections), [`docs/DEMO.md`](DEMO.md) (walkthrough), [`firmware/README.md`](../firmware/README.md) (wiring, fuzzing)
- Test evidence: `test/device_protocol_test.dart`, `test/metamask_compat_test.dart`, `test/metamask_qr_test.dart`, `test/tx_differential_test.dart`, `firmware/host/fuzz.cpp`
- Code: branch `cheesekeeper-v1`, pull request [Radical11/CheeseKeeper- #3](https://github.com/Radical11/CheeseKeeper-/pull/3)

**MetaMask compatibility**

- MetaMask's QR keyring source, read for the integration: [MetaMask/accounts — keyring-eth-qr](https://github.com/MetaMask/accounts/tree/main/packages/keyring-eth-qr) and [KeystoneHQ base keyring](https://github.com/KeystoneHQ/keystone-airgaped-base)
- [EIP-4527: QR code transmission protocol for wallets](https://eips.ethereum.org/EIPS/eip-4527)
- Libraries used as test oracles: `@metamask/eth-qr-keyring` 3.0.2, `@keystonehq/bc-ur-registry-eth` 0.19.1, `@ngraveio/bc-ur` 1.1.13, `@ethereumjs/tx` 5.4.0

**ESP32 physical-attack advisories (Espressif)**

- [AR2022-003: hardware AES core and firmware encryption broken by side-channel attack, ESP32 v3.0](https://documentation.espressif.com/AR2022-003%20Security%20Advisory%20Concerning%20Breaking%20the%20Hardware%20AES%20Core%20and%20Firmware%20Encryption%20of%20ESP32%20Chip%20Revision%20v3.0%20-%20V2.0%20EN.html)
- [AR2023-007: secure boot and flash encryption bypassed by power analysis and fault injection, ESP32-C3/C6](https://documentation.espressif.com/AR2023-007%20Security%20Advisory%20Concerning%20Bypassing%20Secure%20Boot%20and%20Flash%20Encryption%20using%20CPA%20and%20FI%20attack%20on%20ESP32-C3%20and%20ESP32-C6%20EN.html)
- [AR2026-001: XTS-AES pseudo-round bypass by power analysis, ESP32-C5](https://documentation.espressif.com/AR2026-001_Security_Advisory_Concerning_Bypassing_Pseudo-round_Mechanism_of_XTS-AES_Using_CPA_Attack_on_ESP32-C5_EN.html)
- [AR2026-005: AES key recovery by voltage fault injection, ESP32-S3](https://documentation.espressif.com/AR2026-005_Security_Advisory_Concerning_AES_Key_Recovery_Using_Voltage_Fault_Injection_on%20ESP32-S3_EN.html)

**Standards implemented**

- Keys and recovery: [BIP-39](https://github.com/bitcoin/bips/blob/master/bip-0039.mediawiki), [BIP-32](https://github.com/bitcoin/bips/blob/master/bip-0032.mediawiki), [BIP-44](https://github.com/bitcoin/bips/blob/master/bip-0044.mediawiki)
- Ethereum: [EIP-155](https://eips.ethereum.org/EIPS/eip-155), [EIP-1559](https://eips.ethereum.org/EIPS/eip-1559), [EIP-55](https://eips.ethereum.org/EIPS/eip-55), [EIP-681](https://eips.ethereum.org/EIPS/eip-681), [ERC-20](https://eips.ethereum.org/EIPS/eip-20), [EIP-2 (low s)](https://eips.ethereum.org/EIPS/eip-2)
- Cryptography: [RFC 2104 HMAC](https://www.rfc-editor.org/rfc/rfc2104), [RFC 4231 HMAC test vectors](https://www.rfc-editor.org/rfc/rfc4231), [RFC 5869 HKDF](https://www.rfc-editor.org/rfc/rfc5869), [RFC 8018 PBKDF2](https://www.rfc-editor.org/rfc/rfc8018), [RFC 6979 deterministic ECDSA](https://www.rfc-editor.org/rfc/rfc6979), [NIST SP 800-38D (GCM)](https://csrc.nist.gov/pubs/sp/800/38/d/final), [SEC 2 curves](https://www.secg.org/sec2-v2.pdf)
- Encoding: [RFC 8949 CBOR](https://www.rfc-editor.org/rfc/rfc8949), Blockchain Commons UR (BCR-2020-005) and bytewords (BCR-2020-012)

## Appendix: test inventory

The 164 tests (163 run, 1 skipped without a local chain) are spread over eight files; protocol and wallet tests run twice, once against the real firmware core compiled for Windows and once against the app's built-in simulator.

| Test file | What it checks | Tests run |
| --- | --- | --- |
| `device_protocol_test.dart` | Session handshake and tampering, identity pinning, pairing-only sessions, one-time challenges, button and timeout, lockout and wipe, factory reset, transaction decoding and refusals, payee memory, lookalike hold, cooling-off, signing log, screen text | 77 |
| `metamask_qr_test.dart` | CBOR, bytewords, animated fountain QR codes against reference vectors, ERC-4527 payloads, refusals, 5,000 damaged codes | 32 |
| `crypto_test.dart` | HMAC (RFC 4231), PBKDF2, HKDF, P-256 ECDH, AES-GCM, BIP-39/44 vectors, session sealing, read-only key-share regression | 26 |
| `wallet_logic_test.dart` | Amounts, EIP-681 requests, ERC-20 encoding, network URL policy, transaction building, history | 17 |
| `wallet_v4_test.dart` | Phone key share, the phone's signing-log copy, cooling-off, cleanup on erase | 8 |
| `metamask_compat_test.dart` | MetaMask's own keyring: pairing, three signed transaction types, two refusals | 2 |
| `tx_differential_test.dart` | 30,000 fuzzed transactions decoded identically by firmware and app | 1 |
| `chain_integration_test.dart` | Live local chain: ETH and ERC-20 payments signed by the device | 1 (skipped without Ganache) |

Outside `flutter test`: `firmware/host/fuzz.cpp` (1,477 lines; protocol, wallet-creation and RLP fuzzers under AddressSanitizer with a model checker), `tool/metamask_compat/` (MetaMask keyring driver and vector generator), and `firmware/host/ck_sim.cpp` (the firmware core as a Windows program).
