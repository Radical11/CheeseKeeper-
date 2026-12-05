// Compiles contracts/TestToken.sol into contracts/TestToken.json (ABI +
// bytecode). The JSON is committed so the app's tests need no compiler.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import solc from 'solc';

const dir = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'contracts');
const source = fs.readFileSync(path.join(dir, 'TestToken.sol'), 'utf8');
const input = {
  language: 'Solidity',
  sources: { 'TestToken.sol': { content: source } },
  settings: {
    optimizer: { enabled: true, runs: 200 },
    evmVersion: 'shanghai', // what Ganache 7 runs
    outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object'] } },
  },
};
const out = JSON.parse(solc.compile(JSON.stringify(input)));
const errors = (out.errors || []).filter((e) => e.severity === 'error');
if (errors.length) {
  for (const e of errors) console.error(e.formattedMessage);
  process.exit(1);
}
const c = out.contracts['TestToken.sol'].TestToken;
fs.writeFileSync(
  path.join(dir, 'TestToken.json'),
  JSON.stringify({ compiler: solc.version(), abi: c.abi, bytecode: '0x' + c.evm.bytecode.object }, null, 2) + '\n',
);
console.log(`TestToken.json written (${c.evm.bytecode.object.length / 2} bytes of bytecode)`);
