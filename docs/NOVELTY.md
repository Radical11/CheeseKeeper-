# Where CheeseKeeper could be new

> **Status: all four ideas below are implemented in firmware 4.0.0 /
> protocol 4** (device core, PC simulator, in-app simulator, app, tests).
> Wire details are in [PROTOCOL.md](PROTOCOL.md), the security reasoning in
> [SECURITY.md](SECURITY.md). Each section ends with what was built.

Up to firmware 3.x CheeseKeeper was a sound but conventional design: the same
building blocks as Blockstream Jade or a Ledger (key in the device, encrypted
link, on-device decoding and display, button confirmation). That is the right
base, but nothing in it is new. This note lists small changes ("nudges") that
give it something no mainstream hardware wallet ships, checked against what
we could find (December 2026). "Not found" means a few searches turned up
nothing, not a patent search: do one before claiming novelty in public.

The common thread: the big hardware wallets defend the **key**. Most money is
now lost to **scams the owner approves** - poisoned addresses, fake urgency,
transactions signed on someone else's script. CheeseKeeper already reads every
transaction itself and now has a screen, so it can defend the **decision**.

## 1. The device remembers who you pay (lookalike guard) - recommended first

**Idea.** The device keeps its own list of every recipient it has signed for
(in its storage, never on the phone). On each sign request it compares the new
recipient with that list:

- known recipient: show `KNOWN PAYEE` and sign as usual;
- new recipient: show `NEW PAYEE` in the title bar;
- new recipient whose first and last few characters match a known one:
  show `LOOKALIKE!` with both addresses and refuse unless the user holds
  BOOT for several seconds.

**Why it matters.** Address poisoning (an attacker sends you dust from an
address that starts and ends like one you use, hoping you copy it from your
history) is a mass attack: a 2025 USENIX Security study counted about
270 million poisoning transfers and at least 83.8 million USD lost
([arXiv 2501.16681](https://arxiv.org/html/2501.16681v3),
[CMU CyLab](https://cylab.cmu.edu/news/2026/01/07-blockchain-address-poisoning.html)).
A hardware wallet's screen does not help: it faithfully shows the wrong
address you pasted ([MetaMask support](https://support.metamask.io/de/stay-safe/protect-yourself/wallet-and-hardware/address-poisoning-scams/)).

**Prior art found.** Detection lives in phone or browser software (MetaMask),
or in blacklists of known scam addresses that miss fresh ones (D'CENT,
[store.dcentwallet.com](https://store.dcentwallet.com/blogs/post/dcent-spam-phishing-address-detection)).
Address books exist in apps (Tangem, D'CENT, Safe). We found no hardware
wallet whose **signer** detects lookalikes against its own payment history,
where a compromised phone cannot switch the check off.

**Cost.** Small: about 20 bytes per payee in NVS, a prefix/suffix comparison,
two new screens, tests in ck_sim. The screen added in this round is what makes
it usable.

**Built (4.0.0).** The device keeps the last 64 recipients, encrypted under a
key that needs the password and the device secret, and adds a recipient only
after signing for it. Each `sign` is classified `known`, `new` or
`lookalike` (at least 3 leading and 3 trailing hex digits shared with a
known payee, or 8 at the two ends together). Screens: "SIGN?" (known),
"NEW PAYEE" with a page asking to check every group, and "LOOKALIKE!" with a
warning page and both addresses one above the other; a lookalike signs only
after BOOT is held for 5 s ("HOLD 3s" countdown), a short press does nothing.
The app shows the same verdict in its confirmation dialog. Code:
`Device::classify`, `lookalikeScore` (firmware) and their Dart mirrors.

## 2. Cooling-off for new payees

**Idea.** Above a limit chosen at setup, a first payment to a new recipient
is not signed at once: the device shows `NEW PAYEE - WAIT 10:00`, and only
after the delay (device powered and connected) does BOOT sign it. Known
payees and small amounts are unaffected. Changing the limit itself needs the
same delay.

**Why it matters.** Scams work by urgency ("send now or lose everything");
banks use cooling-off periods on new payees for this reason
([OCBC](https://www.ocbc.com/personal-banking/security/secure-banking-ways/cooling-off-periods)).

**Prior art found.** Custodial exchanges delay withdrawals (SwissBorg
Withdrawal Protection, aimed at wrench attacks). Coldcard's spending policy
enforces maximum amounts, a whitelist and a minimum gap between transactions
on the device ([coldcard.com/docs/sssp](https://coldcard.com/docs/sssp/),
[Coinkite blog](https://blog.coinkite.com/spending-policy/)), which is the
closest. A delay that applies only to **new** payees, enforced by a
non-custodial signer, was not found.

**Caveat.** The ESP32 has no clock that survives power-off, so the delay is
measured while the device stays on; that is enough against urgency, not
against someone who can wait.

**Built (4.0.0).** Settings → Protections → "Cooling-off for new payees"
(Off, 10 min, 1 h, 24 h; the device accepts up to 24 h) needs the password and
a button press ("CHANGE RULE? OFF → 1h"). With it on, the first request to a
new or lookalike recipient starts the clock and is answered `cooling_off`
("WAIT - send it again in 60:00"); the same recipient sent again after the
delay, within the next hour, goes to the button. Known payees are never
delayed. Lengthening the delay applies at once; shortening or switching it
off waits out the current delay first. Simpler than the amount limit sketched
above: every first payment waits, whatever the amount.

## 3. Borrow the phone's secure element ("pocket blind oracle")

**Idea.** The ESP32's weak point is that someone who steals it and reads its
flash can guess the password offline. Jade fixes this with a remote server
(the "blind PIN oracle") that holds part of the key and limits guesses
([Blockstream](https://blog.blockstream.com/jade-virtual-secure-element/)).
CheeseKeeper could use the phone instead: the password-derived key also
passes through an HMAC key that lives in the phone's StrongBox / Secure
Enclave, cannot be exported, and needs the phone unlocked for each use. A
stolen device alone is then useless, a stolen phone alone holds no key, and
guessing needs both plus the phone's own screen lock, with the phone's
secure hardware limiting the rate.

**Prior art found.** Jade uses a server; Bitkey keeps a phone key in a 2-of-3
multisig with a hardware key and a server key
([bitkey.world](https://bitkey.world/how-it-works)). Using the companion
phone's secure element as the guess-limiting oracle for a microcontroller
with no secure element was not found.

**Cost.** Medium: Android Keystore / iOS Keychain code through a platform
channel, a protocol 4, and testing on real phones. It also makes the phone
necessary for every payment (it already is in practice: only the paired phone
can talk to the device).

**Built (4.0.0).** New wallets get an HMAC-SHA256 key generated in the
Android Keystore (StrongBox if the phone has one, else the TEE, usable only
while the phone is unlocked; `android/.../KeyShare.kt`). The PBKDF2 output
passes through it before `A` and `U` are derived, so the device needs the
password *and* this phone. Where no keystore exists (web, desktop, tests)
the app falls back to a random key in its storage and says so in Settings.
The device stores which kind is in use (`share` in `info`). Not done yet: iOS
Secure Enclave (no iOS build exists), and rate limiting by the phone's
hardware beyond the screen lock.

## 4. A signing log the device cannot hide

**Idea.** The device keeps a counter of signatures and a hash chain over
everything it ever signed (`log = SHA-256(log ‖ keccak256(tx))`), shows
`#37  log 9f2c…` on screen after each signature and returns it to the app.
The app keeps the same chain; if the device ever signed something the app did
not send (someone else with your password and the device, or a second
compromised app), the numbers stop matching and the app says so.

**Prior art found.** Monotonic counters and tamper-evident logs exist in
other security hardware (WebAuthn authenticators count signatures; patents
describe signed boot-event logs), but we found no hardware wallet that keeps
and shows a hash-chained log of its own signatures.

**Cost.** Small: one counter and 32 bytes in NVS, one screen line, one check
in the app.

**Built (4.0.0).** Before releasing a signature the device writes
`head = keccak256("ck-log-v4" ‖ head ‖ n ‖ keccak256(tx))` to flash (no
signature if that write fails), returns `{n, head}` with the signature and in
`info`, and shows "Signature #37 / log 9F2C1A3B" after signing and on the
idle screen. The app keeps its own chain, recognises its own requests even if
a reply was lost, and shows a red "signing log alert" on the dashboard and in
Settings when the device signed something it did not ask for.

## What would not be new

Device-generated seeds shown on the screen, duress PINs, multisig, Shamir
backups, passkey / P-256 smart accounts and MPC between phone and device all
exist in shipping products. They may still be worth doing, but not as a
novelty claim. Device-side seed generation is now built (firmware 4.2): it
removes the "setup happens on the phone" weakness described in
[SECURITY.md](SECURITY.md).

## Together

The four make one story - *a cold wallet that defends your decisions, not
only your key*: the device knows whom you pay (1), slows down the payments
scammers need (2), cannot be used without your phone (3), and cannot hide
what it signed (4). Cooling-off is off by default; the other three are always
on for wallets set up with firmware 4.
