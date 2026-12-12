import { ethers } from "ethers";

// Usage: npm run fund -- 0xAddress [amountEth]
// Sends test ETH (default 10) from the local node's first unlocked account.
// Works with Ganache (`npm run chain`), Hardhat and Anvil, which all unlock
// pre-funded accounts. Never point this at a real network.

async function main() {
  const [addr, amountEth = "10"] = process.argv.slice(2);
  if (!addr) {
    console.error("Usage: npm run fund -- 0xAddress [amountEth]");
    process.exit(1);
  }

  const rpc = process.env.RPC_URL || "http://127.0.0.1:8545";
  const provider = new ethers.JsonRpcProvider(rpc);
  const { chainId } = await provider.getNetwork();
  if (chainId !== 1337n && chainId !== 31337n) {
    throw new Error(`Refusing to fund on chain ${chainId}: only local dev chains (1337/31337).`);
  }

  const to = ethers.getAddress(addr);
  const value = ethers.parseEther(amountEth);
  const signer = await provider.getSigner(0); // unlocked dev account
  console.log(`Funding ${to} with ${amountEth} ETH from ${await signer.getAddress()} (chain ${chainId})`);
  const tx = await signer.sendTransaction({ to, value });
  console.log("Sent, tx hash:", tx.hash);
  const rcpt = await tx.wait();
  console.log("Confirmed in block:", rcpt.blockNumber);
  console.log("New balance:", ethers.formatEther(await provider.getBalance(to)), "ETH");
}

main().catch((e) => {
  console.error(e.shortMessage || e.message || e);
  process.exit(1);
});
