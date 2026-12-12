# Showing CheeseKeeper

A walkthrough on a public test network (Sepolia): real transactions anyone
can look up on a block explorer, with no real money at stake. About 15
minutes once the board is flashed.

## You need

- The ESP32 board with CheeseKeeper firmware (colour screen or OLED
  recommended: it is what makes the device trustworthy on its own).
- The Android phone with the app, paired with the board (*Get started* →
  *Find device* → compare the ID on the screen → press BOOT).
- MetaMask (browser extension with a webcam, or MetaMask Mobile on a second
  phone), switched to the Sepolia network.
- Some Sepolia ETH in MetaMask: a faucet such as Google Cloud's, Alchemy's
  or Infura's (they need a sign-in).

## 1. A payment signed by the device

1. In MetaMask, send 0.05 Sepolia ETH to the CheeseKeeper address (the app's
   *Receive* tab shows it as a QR code).
2. In the app, *Send* 0.01 ETH back to your MetaMask address.
3. Point at the device screen: it decoded the transaction itself and shows
   **NEW PAYEE**, the amount and the full address. The phone cannot change
   what it shows. Press BOOT.
4. Open the transaction on sepolia.etherscan.io (link in the app).

## 2. MetaMask using the CheeseKeeper as its hardware wallet

1. App: *Wallet → Use with MetaMask*. MetaMask: account menu → add a
   hardware wallet → the QR-based option (*QR-based* / *Other QR wallet*) →
   scan the code → tick **Account 1**. MetaMask now shows the CheeseKeeper's address and
   balance; it holds no key.
2. In MetaMask, send 0.01 ETH from that account to any address. MetaMask
   shows an (animated) QR code.
3. App: *Scan MetaMask request*. The review shows what the transaction really
   does; the device screen shows it again. Password, BOOT.
4. MetaMask: *Get signature* → scan the app's QR code → MetaMask broadcasts.
   The app already knows the transaction hash.

## 3. The scam it stops: address poisoning

Attackers send you dust from an address that starts and ends like one you
use, hoping you copy it from your history.

1. Pay an address once (step 1 did: your MetaMask address).
2. Send again, to the same address with the middle characters changed (keep
   the first 3 and last 3 hex digits, lower case).
3. The device screen turns red, the Keeper looks alarmed: **LOOKALIKE!**, new
   and old address one above the other. A press does nothing; it signs only
   if BOOT is held for 5 seconds. Let it time out.

Optional: *Settings → Protections → Cooling-off* (10 min): a first payment to
a new address now waits, which defeats "pay me right now" pressure.

## 4. Blind signing, refused

Open MetaMask's test site (metamask.github.io/test-dapp), connect the
CheeseKeeper account, and try *Personal Sign*, *Sign Typed Data v4* or an
ERC-20 *Approve*. Scan the request in the app: it refuses and says why.
Signed messages and approvals are how most wallet drainers work, and the
device signs only what it can show in full.

## 5. Show the engineering

- `flutter test`: 160+ tests, including the protocol suite against the real
  firmware core, and `test/metamask_compat_test.dart`, which runs
  **MetaMask's own keyring code** against the app and the device.
- `firmware/host/fuzz.ps1`: the firmware core under AddressSanitizer with a
  model-checked protocol fuzzer (it found and fixed a real bug: a request
  outliving a broken session was answered in clear).
- `docs/SECURITY.md`: threat model case by case, and what is not protected.

## In one paragraph

CheeseKeeper is an open-source Ethereum hardware wallet built on a $5 ESP32
and an Android app. The key never leaves the device; the device decodes
every transaction itself, shows it on its own screen, and signs only after
the password and a button press. Beyond the usual hardware-wallet model it
remembers whom you have paid and stops address-poisoning lookalikes, can
make first payments to new addresses wait, uses the phone's secure hardware
as a second key, and keeps a tamper-evident signing log. It works as
MetaMask's QR hardware wallet (ERC-4527), verified against MetaMask's own
keyring code, and refuses the blind signatures behind most wallet drains.
