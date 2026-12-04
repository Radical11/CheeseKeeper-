// Deploys a TestToken on the local dev chain and mints some to an address,
// so token payments can be tried in the app (Wallet -> Add token).
//
//   npm run token -- 0xYourCheeseKeeperAddress [amount] [symbol] [decimals]
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ethers } from 'ethers';

const [to, amount = '1000', symbol = 'TST', decimals = '18'] = process.argv.slice(2);
if (!to || !ethers.isAddress(to)) {
  console.error('usage: npm run token -- <address> [amount] [symbol] [decimals]');
  process.exit(1);
}
const url = process.env.RPC_URL || 'http://127.0.0.1:8545';
const provider = new ethers.JsonRpcProvider(url);
const { chainId } = await provider.getNetwork();
if (chainId !== 1337n && chainId !== 31337n) {
  console.error(`Refusing to deploy on chain ${chainId}: local dev chains only.`);
  process.exit(1);
}
const art = JSON.parse(
  fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'contracts', 'TestToken.json'), 'utf8'),
);
const signer = await provider.getSigner(0);
const factory = new ethers.ContractFactory(art.abi, art.bytecode, signer);
const token = await factory.deploy(`Test ${symbol}`, symbol, Number(decimals));
await token.waitForDeployment();
const tx = await token.mint(to, ethers.parseUnits(amount, Number(decimals)));
await tx.wait();
console.log(`${symbol} deployed at ${await token.getAddress()}`);
console.log(`minted ${amount} ${symbol} to ${to}`);
console.log('In the app: Wallet -> Add token -> paste the contract address.');
