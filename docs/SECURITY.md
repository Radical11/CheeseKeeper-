# CheeseKeeper security model

CheeseKeeper is a hobby/educational hardware wallet. It has not been
audited. This page explains what it protects against, what it does not, and
how to harden it.

## The three factors

| Factor | Where | Role |
|---|---|---|
| Vault | phone storage | the wallet key, AES-256-GCM encrypted under a key that needs the password **and** the device secret |
| Password | your head | derives the device-check key `A` and the phone-only key `E` (PBKDF2, 210 000 iterations) |
| Device secret `S` | ESP32 flash | 32 random bytes; released only after a password proof **and** a BOOT button press |

The wallet key exists in plain form only in the phone's RAM for the moment
it takes to sign a transaction (or show the recovery phrase), then is
overwritten.

## What an attacker needs, case by case

| Attacker has | Result |
|---|---|
| The phone (vault) | Needs `S`, which only the device releases. Offline password guessing is impossible: the vault cannot be checked without `S` |
| The device | Needs the vault, which is only on the phone. Online guessing is limited to 10 tries (with growing delays), then the device erases itself |
| Phone + device, not the password | 10 online guesses, then the device is erased. The vault then cannot be decrypted by anyone, so only the recovery phrase restores the funds |
| Malware on the phone, device nearby | Can see the password if it captures typing, but cannot get `S` without a physical press of BOOT, which only happens when you are signing. Treat an unexpected "press the button" prompt as an attack |
| Radio eavesdropper | Sees proofs and the masked secret. Proofs are single-use, action-bound and expire in 60 s; the secret is masked with a key derived from the password, so recording the radio does not reveal `S` without the password. With the password it would (see limits) |
| The recovery phrase | Everything. Keep it offline |

## Design choices

- **Password checked by the device, not the phone.** The phone holds no value
  that confirms a guessed password, so a stolen phone allows no offline
  brute force. The device enforces the attempt limit and stores the failure
  counter *before* it checks a proof, so cutting power mid-check does not
  reset it.
- **Challenge-response with domain separation.** The device issues a fresh
  16-byte nonce per attempt; proofs are bound to an action label
  (`verify`/`unlock`/`wipe`), so a captured `verify` proof cannot unlock.
- **Physical confirmation.** Releasing the secret, pairing a new owner and
  wiping all need BOOT to be pressed within 30 s while the LED blinks fast.
- **Self-erase and factory reset.** 10 wrong passwords, or holding BOOT for
  10 s, erase the device. Without `S`, the phone vault is unreadable.
- **Self-test.** At boot the device checks its HMAC implementation against
  RFC 4231 and sanity-checks the RNG; it refuses to run on failure. The radio
  is started first because the ESP32 RNG is only a true RNG while the radio
  runs.
- **Standards for the wallet.** BIP39 mnemonic, BIP32/BIP44 path
  `m/44'/60'/0'/0/0`, EIP-155 signed legacy transactions.

## Known limits (read before using real funds)

1. **ESP32 flash is not encrypted by default.** Someone with the device and
   a USB cable can read `A` and `S` from flash. With `A` they can attempt
   offline password guesses against it (PBKDF2 slows each guess, but a weak
   password will fall). They still need the phone's vault to steal funds.
   **Mitigation:** enable *flash encryption* and *NVS encryption* (and
   ideally *secure boot*) on the ESP32. This is a one-way eFuse operation;
   follow Espressif's guides for your chip
   (docs.espressif.com → Security → Flash Encryption / Secure Boot v2), using
   *Release* mode only once you are sure. Use a strong password regardless.
2. **The BLE link itself is not encrypted or paired.** All security is in
   the application protocol above. A nearby attacker can connect when your
   phone is not connected and spend your 10 tries (erasing the device: a
   denial of service, not a theft; restore with the recovery phrase). They
   cannot get `S` without the password and a button press.
3. **The phone signs.** The key is decrypted on the phone to sign. A fully
   compromised phone that also captures your password can steal funds at the
   moment you approve a payment. The device does not show the transaction,
   so it cannot detect a swapped recipient: always check the review screen.
4. **The simulator is not secure.** Debug builds offer a "Simulated
   CheeseKeeper" that runs inside the app. Release builds do not include it.
5. **Local RPC is plain HTTP.** The Android app allows cleartext traffic so it
   can talk to a Ganache node on your LAN. Use `https://` URLs for public
   networks.
6. **No audit, no warranty.** Test with a local chain or a testnet first.

## Reporting

Open an issue on the repository with details and steps to reproduce.
