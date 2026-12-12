// Drives MetaMask's own QR hardware-wallet keyring (@metamask/eth-qr-keyring,
// the code inside MetaMask) against the CheeseKeeper app, line by line over
// stdin/stdout (JSON). Run by test/metamask_compat_test.dart:
//
//   app -> {"pair": "UR:CRYPTO-HDKEY/..."}        the account QR code
//   us  -> {"accounts": [...], "name": "..."}     what MetaMask lists
//   us  -> {"sign": {"label", "parts": [...]}}    an animated request QR
//   app -> {"ur": "UR:ETH-SIGNATURE/..."} or {"refused": "code"}
//   us  -> {"result": {...}}                      the signed transaction
//   us  -> {"done": true}
import readline from 'node:readline';

import { QrKeyring } from '@metamask/eth-qr-keyring';
import { TransactionFactory } from '@ethereumjs/tx';
import { Common, Chain, Hardfork } from '@ethereumjs/common';
import { UR, UREncoder, URDecoder } from '@ngraveio/bc-ur';

const rl = readline.createInterface({ input: process.stdin });
const lines = rl[Symbol.asyncIterator]();
const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\n');
async function receive() {
  const { value, done } = await lines.next();
  if (done) throw new Error('app closed the pipe');
  return JSON.parse(value);
}

// The fragment length MetaMask's request is cut into (small values force an
// animated, fountain-coded QR).
let fragmentLength = 400;
let label = '';

const bridge = {
  async requestScan(request) {
    if (request.type !== 'sign') throw new Error('unexpected scan request ' + request.type);
    const { type, cbor } = request.request.payload;
    const encoder = new UREncoder(new UR(Buffer.from(cbor, 'hex'), type), fragmentLength);
    const parts = [];
    const count = encoder.fragmentsLength;
    // MetaMask loops its animation for as long as it takes; give the app plenty.
    for (let i = 0; i < (count > 1 ? count * 10 : 1); i++) parts.push(encoder.nextPart());
    send({ sign: { label, requestId: request.request.requestId, fragments: count, parts } });
    const answer = await receive();
    if (answer.refused) throw new Error('refused: ' + answer.refused);
    const decoder = new URDecoder();
    decoder.receivePart(answer.ur.toLowerCase());
    if (!decoder.isSuccess()) throw new Error('signature QR did not decode');
    const ur = decoder.resultUR();
    return { type: ur.type, cbor: ur.cbor.toString('hex') };
  },
};

const common = new Common({ chain: Chain.Sepolia, hardfork: Hardfork.Cancun });
const payee = '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';
const usdcSepolia = '0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238';
const word = (hex) => hex.replace(/^0x/, '').toLowerCase().padStart(64, '0');
const transfer = '0xa9059cbb' + word(payee) + word((5_000_000).toString(16));
const approve = '0x095ea7b3' + word(payee) + 'f'.repeat(64);

const scenarios = [
  { label: 'eip1559-eth', fragment: 400, tx: { type: 2, nonce: 3, to: payee, value: 10n ** 16n, gasLimit: 21000n, maxFeePerGas: 30n * 10n ** 9n, maxPriorityFeePerGas: 1500000000n } },
  { label: 'legacy-eth', fragment: 40, tx: { type: 0, nonce: 4, to: payee, value: 123456789n, gasLimit: 21000n, gasPrice: 20n * 10n ** 9n } },
  { label: 'eip1559-usdc', fragment: 30, tx: { type: 2, nonce: 5, to: usdcSepolia, value: 0n, gasLimit: 65000n, maxFeePerGas: 30n * 10n ** 9n, maxPriorityFeePerGas: 1500000000n, data: transfer } },
  { label: 'eip1559-approve', fragment: 60, tx: { type: 2, nonce: 6, to: usdcSepolia, value: 0n, gasLimit: 65000n, maxFeePerGas: 30n * 10n ** 9n, maxPriorityFeePerGas: 1500000000n, data: approve } },
];

async function main() {
  const { pair } = await receive();
  const keyring = new QrKeyring({ bridge });
  keyring.pairDevice(pair);
  const page = await keyring.getFirstPage();
  keyring.setAccountToUnlock(0);
  const [address] = await keyring.addAccounts(1);
  send({ accounts: [address], page: page.map((p) => p.address), name: keyring.getName(), mode: keyring.getMode() });

  for (const s of scenarios) {
    label = s.label;
    fragmentLength = s.fragment;
    const tx = TransactionFactory.fromTxData(s.tx, { common });
    try {
      const data = await keyring.signTransaction(address, tx);
      const signed = TransactionFactory.fromTxData(data, { common });
      send({
        result: {
          label,
          ok: true,
          valid: signed.verifySignature(),
          sender: signed.getSenderAddress().toString(),
          hash: '0x' + Buffer.from(signed.hash()).toString('hex'),
          raw: '0x' + Buffer.from(signed.serialize()).toString('hex'),
        },
      });
    } catch (e) {
      send({ result: { label, ok: false, error: String(e.message || e) } });
    }
  }

  label = 'personal-message';
  fragmentLength = 400;
  try {
    await keyring.signPersonalMessage(address, '0x' + Buffer.from('Sign in to example.com').toString('hex'));
    send({ result: { label, ok: true } });
  } catch (e) {
    send({ result: { label, ok: false, error: String(e.message || e) } });
  }
  send({ done: true });
  rl.close();
}

main().catch((e) => {
  send({ fatal: String(e.stack || e) });
  process.exit(1);
});
